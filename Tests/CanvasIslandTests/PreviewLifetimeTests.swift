import Foundation
import Testing
@testable import Base
@testable import Runtime
@testable import Stage
@testable import CanvasAssembly
@testable import TestSupport

// VOI-281 Task 10: a served preview's server lives as long as an island on
// some board holds it. Removing the island releases the hold; removing a
// board's last px0 island releases the board's px0 hold (U10 (a), C7).

@Suite("Preview lifetime")
@MainActor
struct PreviewLifetimeTests {
    private func board(_ id: UUID = UUID()) -> BoardCanvasCoordinator {
        BoardCanvasCoordinator(boardID: id, sessionID: "s", events: [],
                               appendEvent: { _ in }, narrationSink: { _ in }, sendToPage: { _, _ in })
    }

    @Test("removing a Preview island reports it once")
    func removalReportsPreviewOnce() throws {
        let board = board()
        var removed: [String] = []
        board.onPreviewRemoved = { id, _ in removed.append(id) }
        let preview = try board.registerPreview(url: "http://127.0.0.1:3000", title: "P")
        board.removeIsland(islandID: preview.id)
        #expect(removed == [preview.id])
    }

    @Test("the last px0 island removed is reported with its task id, and no px0 preview is left")
    func lastPx0IslandIsVisible() throws {
        let board = board()
        var removed: [(String, String?)] = []
        board.onPreviewRemoved = { removed.append(($0, $1)) }
        let a = try board.revealPreview(url: "http://127.0.0.1:4001/a", title: "a", taskID: "px0:a")
        let b = try board.revealPreview(url: "http://127.0.0.1:4001/b", title: "b", taskID: "px0:b")
        board.removeIsland(islandID: a.id)
        #expect(removed.last?.0 == a.id && removed.last?.1 == "px0:a")
        #expect(board.hasPreview(taskIDPrefix: "px0:"))
        board.removeIsland(islandID: b.id)
        #expect(!board.hasPreview(taskIDPrefix: "px0:"))
    }

    @Test("removing an island on one board keeps the other board's server; removing the other stops it")
    func removingOnOneBoardKeepsTheOtherBoardsServer() throws {
        let launcher = FakeServeLauncher()
        let supervisor = ServeSupervisor(launcher: launcher, probe: { _, _ in true })
        let boardA = board(), boardB = board()
        ServedPreviewLifetime.wire(boardA, supervisor: supervisor)
        ServedPreviewLifetime.wire(boardB, supervisor: supervisor)
        let pa = try boardA.registerPreview(url: "http://127.0.0.1:3000", title: "A")
        let pb = try boardB.registerPreview(url: "http://127.0.0.1:3000", title: "B")
        let recipe = ResolvedServeRecipe(kind: .devServer, command: "pnpm dev", folder: "/repo", portHint: nil, readyPath: "/", title: "W")
        _ = try supervisor.acquire(recipe, launch: .shell("pnpm dev"), holder: .init(boardID: boardA.boardID, token: pa.id))
        _ = try supervisor.acquire(recipe, launch: .shell("pnpm dev"), holder: .init(boardID: boardB.boardID, token: pb.id))
        boardA.removeIsland(islandID: pa.id)
        #expect(launcher.units[0].isAlive)
        boardB.removeIsland(islandID: pb.id)
        #expect(!launcher.units[0].isAlive)
    }

    @Test("removing an unrelated Preview preserves a held px0 server before any citation island exists")
    func unrelatedRemovalKeepsPx0Hold() throws {
        let launcher = FakeServeLauncher()
        let supervisor = ServeSupervisor(launcher: launcher, probe: { _, _ in true })
        let board = board()
        ServedPreviewLifetime.wire(board, supervisor: supervisor)
        let holder = ServeHolder(boardID: board.boardID, token: "px0")
        let recipe = ResolvedServeRecipe(kind: .code, command: nil, folder: "/repo", portHint: nil, readyPath: "/", title: "px0")
        let handle = try supervisor.acquire(recipe, launch: .shell("px0"), holder: holder)
        let unrelated = try board.registerPreview(url: "http://127.0.0.1:3000", title: "Web")
        #expect(!board.hasPreview(taskIDPrefix: "px0:"))
        board.removeIsland(islandID: unrelated.id)
        #expect(launcher.units[0].isAlive)
        #expect(supervisor.key(for: holder) == handle.key)
        supervisor.release(holder)
    }

    @Test("removing the last px0 island releases the board's px0 hold")
    func px0ReleasedWithLastIsland() throws {
        let launcher = FakeServeLauncher()
        let supervisor = ServeSupervisor(launcher: launcher, probe: { _, _ in true })
        let board = board()
        ServedPreviewLifetime.wire(board, supervisor: supervisor)
        let px0 = ResolvedServeRecipe(kind: .code, command: nil, folder: "/repo", portHint: nil, readyPath: "/", title: "px0")
        _ = try supervisor.acquire(px0, launch: .argv(executable: URL(fileURLWithPath: "/bin/px0"), arguments: ["-port", "{port}"]),
                                   holder: .init(boardID: board.boardID, token: "px0"))
        let a = try board.revealPreview(url: "http://127.0.0.1:4001/a", title: "a", taskID: "px0:a")
        let b = try board.revealPreview(url: "http://127.0.0.1:4001/b", title: "b", taskID: "px0:b")
        board.removeIsland(islandID: a.id)
        #expect(launcher.units[0].isAlive)
        board.removeIsland(islandID: b.id)
        #expect(!launcher.units[0].isAlive)
    }
}
