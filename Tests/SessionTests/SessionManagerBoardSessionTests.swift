import Foundation
import Testing
@testable import Base
@testable import Work

// VOI-71 follow-on: a board RESOLVES to a session.
//
// A board is the thing you select and the thing you talk to. Everything downstream of selection
// (`send`, `dispatchVoiceBrief`, `lookUp`, the voice panel, project learning)
// already speaks `AgentSession`, so rather than teach each of them about
// boards, one resolution turns a board into the session those callers want.
//
// The resolution mints a SYNTHETIC session: a value that carries the board's
// cwd and its pinned session id, has no pid, and can therefore be handed to
// the voice panel unchanged.

@MainActor
@Suite("SessionManager — a board resolves to a session")
struct SessionManagerBoardSessionTests {

    private func scratchStore() throws -> BoardStore {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sm-board-session-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return BoardStore(directory: dir)
    }

    // MARK: - Headless

    @Test("a headless board resolves to a synthetic session standing in for it")
    func headlessResolvesToASyntheticSession() throws {
        let manager = SessionManager(boardStore: try scratchStore())
        let template = Board.headless(name: "fresh", cwd: "/repo", agent: .claude)
        let board = manager.createBoard(name: template.name, cwd: template.cwd, target: template.target)
        guard case let .headless(_, pinned) = board.target else {
            Issue.record("expected a headless target"); return
        }

        guard let session = manager.session(for: board) else {
            Issue.record("a headless board must resolve to something to talk to"); return
        }
        #expect(session.pid == nil)
        #expect(session.backgroundID == nil)
        #expect(session.cwd == "/repo")
        #expect(session.kind == "headless")
        #expect(session.sessionID == pinned.uuidString.lowercased())
        #expect(session.name == "fresh")
        #expect(session.activity == nil)
        #expect(session.startedAt == board.createdAt)
    }

    @Test("the synthetic session's id is its pinned session id, stably across resolutions")
    func syntheticIDIsStable() throws {
        // `id` is what the voice panel scopes its phase to, what the sidebar
        // would tag with, and what the outcome store keys on. Deriving it
        // from the pinned uuid — rather than minting one per resolution —
        // is what stops a Talk panel losing its own conversation.
        let manager = SessionManager(boardStore: try scratchStore())
        let template = Board.headless(name: "fresh", cwd: "/repo", agent: .claude)
        let board = manager.createBoard(name: template.name, cwd: template.cwd, target: template.target)
        guard case let .headless(_, pinned) = board.target else {
            Issue.record("expected a headless target"); return
        }
        #expect(manager.session(for: board)?.id == pinned.uuidString.lowercased())
        #expect(manager.session(for: board)?.id == manager.session(for: board)?.id)
    }

    @Test("a headless board's synthetic session carries a label a person can hear")
    func syntheticSessionHasAVoiceLabel() throws {
        let manager = SessionManager(boardStore: try scratchStore())
        let template = Board.headless(name: "fresh", cwd: "/some/repo", agent: .claude)
        let board = manager.createBoard(name: template.name, cwd: template.cwd, target: template.target)
        #expect(manager.session(for: board)?.voiceLabel == "repo")
    }
}
