import Foundation
import Testing
@testable import Base
@testable import Runtime
@testable import Stage
@testable import Work
@testable import TestSupport

// VOI-281 Task 10: deleting or clearing a board releases every served
// preview the board holds (U10 (a)).

@MainActor
@Suite("Served preview teardown")
struct ServedPreviewTeardownTests {
    private func manager() throws -> SessionManager {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sm-served-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return SessionManager(boardStore: BoardStore(directory: dir))
    }

    @Test("deleting a board releases its served previews once")
    func deleteReleases() throws {
        let manager = try manager()
        let board = manager.createBoard(name: "canvas", cwd: "/tmp/x", target: .headless(agent: .claude, sessionID: UUID(uuidString: "00000000-0000-4000-8000-00000000a004")!))
        var released: [UUID] = []
        manager.releaseServedPreviews = { released.append($0) }
        manager.deleteBoard(board)
        #expect(released == [board.id])
    }

    @Test("clearing a board releases its served previews once")
    func clearReleases() throws {
        let manager = try manager()
        let board = manager.createBoard(name: "canvas", cwd: "/tmp/x", target: .headless(agent: .claude, sessionID: UUID(uuidString: "00000000-0000-4000-8000-00000000a004")!))
        var released: [UUID] = []
        manager.releaseServedPreviews = { released.append($0) }
        manager.clearBoard(board, memory: false)
        #expect(released == [board.id])
    }
}
