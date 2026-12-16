import Foundation
import Testing
@testable import Base
@testable import Work
@testable import TestSupport

// VOI-232: the permission probe moved out of AppModel. It raises one Bash
// question on the selected board through the real broker, and answers it
// itself; with no board selected it raises nothing.


/// Polls `condition` on the main actor until it holds or `seconds` pass.
@MainActor
private func poll(_ seconds: Double = 3, _ condition: () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return condition()
}

@MainActor
@Suite("PermissionProbe")
struct PermissionProbeTests {

    private func manager() throws -> SessionManager {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("permission-probe-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let manager = SessionManager(boardStore: BoardStore(directory: dir),
                                     lookups: LookupCoordinator(runner: { _, _, _, _, _, _ in .failure(.cancelled) }))
        // Every tool call is asked about, so the probe's question is put.
        manager.permissions.policy = .confirmEverything
        return manager
    }

    @Test("only CANVAS_PERMISSION_PROBE=1 asks for it")
    func requestedByName() {
        #expect(PermissionProbe.isRequested(["CANVAS_PERMISSION_PROBE": "1"]))
        #expect(!PermissionProbe.isRequested(["CANVAS_PERMISSION_PROBE": "0"]))
        #expect(!PermissionProbe.isRequested([:]))
    }

    @Test("it puts one Bash question on the selected board and answers it itself")
    func raisesAndAnswersOneQuestion() async throws {
        let manager = try manager()
        let board = Board(name: "probe board", cwd: "/repo", target: .headless(agent: .claude, sessionID: UUID(uuidString: "00000000-0000-4000-8000-00000000a003")!))
        manager.boards = [board]
        manager.selectedSessionID = board.id.uuidString

        PermissionProbe.raise(on: manager, settle: 0, lifetime: 0.3)

        let polled1 = await poll { !manager.permissions.pending.isEmpty }
        #expect(polled1)
        let pending = try #require(manager.permissions.pending.first)
        #expect(pending.request.toolName == "Bash")
        #expect(pending.source.boardName == "probe board")
        #expect(pending.source.briefExcerpt == "permission surface probe")
        let polled2 = await poll { manager.permissions.pending.isEmpty }
        #expect(polled2)
    }

    @Test("with no board selected it raises nothing")
    func noBoardNoQuestion() async throws {
        let manager = try manager()
        PermissionProbe.raise(on: manager, settle: 0, lifetime: 0.1)
        try await Task.sleep(for: .milliseconds(200))
        #expect(manager.permissions.pending.isEmpty)
    }
}
