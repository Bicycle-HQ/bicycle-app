import Foundation
import Testing
@testable import Base
@testable import Work

// VOI-82: a board picks its agent when you create it.
//
// A board is Canvas's own unit of work, something a person CREATES. The
// whole point is that the dispatch target is decided once, at creation, and
// stored, rather than inferred per dispatch from whatever happens to be
// selected in the sidebar.

@Suite("Board — the model")
struct BoardModelTests {

    @Test("a headless board routes to a headless fork of its pinned session id")
    func headlessRoutesToFork() {
        let pinned = UUID()
        let board = Board(name: "canvas", cwd: "/tmp/x",
                          target: .headless(agent: .claude, sessionID: pinned))
        #expect(board.target.lane == .headlessFork(agent: .claude, sessionID: pinned))
    }

    @Test("a headless board pins its session id at creation, before any dispatch")
    func headlessPinsIDAtCreation() {
        // VOI-70 proved every `claude -p` run writes a Stop event into the
        // spool. The only way to tell "an agent Canvas spawned finished" from
        // "a user session finished" is to know the spawned id BEFORE the
        // event lands — so the id must exist when the board does.
        let board = Board.headless(name: "canvas", cwd: "/tmp/x", agent: .codex)
        guard case let .headless(_, sessionID) = board.target else {
            Issue.record("expected a headless target"); return
        }
        #expect(sessionID != UUID(uuidString: "00000000-0000-0000-0000-000000000000"))
    }

    @Test("a board knows the session id its history is keyed by")
    func boardSessionID() {
        // One derivation, used by the conversation scope, the outcome-card
        // scope and the Stop-event filter alike. The lowercasing is not
        // cosmetic: `--session-id` names the child transcript verbatim in
        // lowercase, and the Stop event carries it back the same way, so a
        // `UUID.uuidString` compared as-is would never match.
        let pinned = UUID()
        let headless = Board(name: "h", cwd: "/h", target: .headless(agent: .claude, sessionID: pinned))
        #expect(headless.sessionID == pinned.uuidString.lowercased())
    }

    @Test("every field survives an encode/decode round trip, per target case")
    func codableRoundTrip() throws {
        // A Codable enum with associated values breaks per-case, not all at
        // once — same lesson as ComprehensionSeamsTests.
        let claude = Board(name: "a", cwd: "/a", target: .headless(agent: .claude, sessionID: UUID()), autoNamed: true)
        let headless = Board(name: "h", cwd: "/h", target: .headless(agent: .codex, sessionID: UUID()))
        for original in [claude, headless] {
            let data = try JSONEncoder().encode(original)
            let decoded = try JSONDecoder().decode(Board.self, from: data)
            #expect(decoded == original)
        }
    }

    // MARK: - Whose name it is (VOI-29)

    @Test("a board is not auto-named unless it says so")
    func autoNamedDefaultsToFalse() {
        #expect(Board(name: "a", cwd: "/a", target: .headless(agent: .claude, sessionID: UUID())).autoNamed == false)
        #expect(Board.headless(name: "h", cwd: "/h", agent: .claude).autoNamed == false)
        #expect(Board.headless(name: "h", cwd: "/h", agent: .claude, autoNamed: true).autoNamed)
    }

    @Test("a board file written before VOI-29 decodes as the person's own name")
    func oldBoardJSONDecodesAsUserNamed() throws {
        // The field did not exist, so a board saved by an older build has no
        // `autoNamed` key at all. `false` is the only safe default: every name
        // in such a file came from the New Board sheet, i.e. from a person,
        // and an automatic rename must never overwrite one.
        let old = """
        {"createdAt":760000000,"cwd":"/repo","id":"11111111-2222-3333-4444-555555555555",\
        "name":"my board","target":{"attached":{"sessionID":"sess-1"}}}
        """
        let board = try JSONDecoder().decode(Board.self, from: Data(old.utf8))
        #expect(board.autoNamed == false)
        #expect(board.name == "my board")
        guard case .headless(.claude, _) = board.target else {
            Issue.record("expected a headless Claude target, got \(board.target)"); return
        }
    }

    // MARK: - Attached boards are gone (2026-10-11)

    @Test("an old attached board decodes as a headless Claude board with the same id")
    func oldAttachedBoardDecodesAsHeadlessClaude() throws {
        let old = """
        {"createdAt":760000000,"cwd":"/repo","id":"11111111-2222-3333-4444-555555555555",\
        "name":"my board","target":{"attached":{"sessionID":"7c9e6679-7425-40de-944b-e07fc1f90ae7"}}}
        """
        let board = try JSONDecoder().decode(Board.self, from: Data(old.utf8))
        #expect(board.target == .headless(agent: .claude,
                                          sessionID: UUID(uuidString: "7c9e6679-7425-40de-944b-e07fc1f90ae7")!))
        #expect(board.sessionID == "7c9e6679-7425-40de-944b-e07fc1f90ae7")
    }

    @Test("an old attached board whose session id is not a UUID decodes as headless Claude")
    func oldAttachedBoardWithNonUUIDDecodesAsHeadlessClaude() throws {
        let old = """
        {"createdAt":760000000,"cwd":"/repo","id":"11111111-2222-3333-4444-555555555555",\
        "name":"my board","target":{"attached":{"sessionID":"sess-1"}}}
        """
        let board = try JSONDecoder().decode(Board.self, from: Data(old.utf8))
        guard case let .headless(agent, _) = board.target else {
            Issue.record("expected a headless target, got \(board.target)"); return
        }
        #expect(agent == .claude)
    }

    // MARK: - Golden files (VOI-190)

    /// Board files exactly as builds before the harness identity wrote them.
    /// The agent is a bare string, and each harness's continuation sits
    /// under the key it always had. `Board.Agent` became `HarnessID`; these
    /// pin that nothing on disk noticed.
    static let goldenCodexBoard = """
    {"createdAt":760000000,"cwd":"/repo","id":"11111111-2222-3333-4444-555555555555",\
    "name":"codex board","autoNamed":false,\
    "target":{"headless":{"agent":"codex","sessionID":"22222222-3333-4444-5555-666666666666"}},\
    "codexThreadID":"01a05aab-f2ff-7eb1-a94c-b665bee6c16f"}
    """
    static let goldenClaudeBoard = """
    {"createdAt":760000000,"cwd":"/repo","id":"11111111-2222-3333-4444-555555555556",\
    "name":"claude board","autoNamed":false,\
    "target":{"headless":{"agent":"claude","sessionID":"22222222-3333-4444-5555-666666666667"}},\
    "lookupSessionID":"0b0f5c1a-1111-2222-3333-444444444444"}
    """

    @Test("a headless Codex board file decodes, with its thread as the Codex continuation")
    func goldenCodexBoardDecodes() throws {
        let board = try JSONDecoder().decode(Board.self, from: Data(Self.goldenCodexBoard.utf8))
        #expect(board.target == .headless(agent: .codex,
                                          sessionID: UUID(uuidString: "22222222-3333-4444-5555-666666666666")!))
        #expect(board.sessions?.map(\.id) == ["01a05aab-f2ff-7eb1-a94c-b665bee6c16f"])
        #expect(board.sessions?.first?.harness == .codex)
    }

    @Test("a headless Claude board file decodes, with its lookup session as the Claude continuation")
    func goldenClaudeBoardDecodes() throws {
        let board = try JSONDecoder().decode(Board.self, from: Data(Self.goldenClaudeBoard.utf8))
        #expect(board.target == .headless(agent: .claude,
                                          sessionID: UUID(uuidString: "22222222-3333-4444-5555-666666666667")!))
        #expect(board.sessions?.map(\.id) == ["0b0f5c1a-1111-2222-3333-444444444444"])
        #expect(board.sessions?.first?.harness == .claude)
    }

    @Test("a decoded board re-encodes under the same keys, the agent still a bare string",
          arguments: [BoardModelTests.goldenCodexBoard, BoardModelTests.goldenClaudeBoard])
    func goldenBoardReencodesUnderTheSameKeys(golden: String) throws {
        let board = try JSONDecoder().decode(Board.self, from: Data(golden.utf8))
        let original = try JSONSerialization.jsonObject(with: Data(golden.utf8)) as! [String: Any]
        let written = try JSONSerialization.jsonObject(with: JSONEncoder().encode(board)) as! [String: Any]
        #expect((written["target"] as? NSObject) == (original["target"] as? NSObject))
        for key in ["codexThreadID", "lookupSessionID", "continuations"] { #expect(written[key] == nil, "key \(key)") }
    }
}

@Suite("Board — the store")
struct BoardStoreTests {

    private func scratch() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("board-store-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("a saved board is loaded back identically")
    func saveThenLoad() throws {
        let store = BoardStore(directory: try scratch())
        let board = Board(name: "canvas", cwd: "/tmp/x", target: .headless(agent: .claude, sessionID: UUID()))
        try store.save(board)
        #expect(try store.loadAll() == [board])
    }

    @Test("saving the same board id twice replaces, never duplicates")
    func saveIsUpsert() throws {
        let store = BoardStore(directory: try scratch())
        var board = Board(name: "v1", cwd: "/tmp/x", target: .headless(agent: .claude, sessionID: UUID()))
        try store.save(board)
        board.name = "v2"
        try store.save(board)
        let loaded = try store.loadAll()
        #expect(loaded.count == 1)
        #expect(loaded.first?.name == "v2")
    }

    @Test("a missing directory means no boards, not an error")
    func missingDirectoryIsEmpty() throws {
        let store = BoardStore(directory: try scratch().appendingPathComponent("never-created"))
        #expect(try store.loadAll().isEmpty)
    }

    @Test("one unreadable file does not take the other boards down")
    func corruptFileIsSkipped() throws {
        let dir = try scratch()
        let store = BoardStore(directory: dir)
        let good = Board(name: "good", cwd: "/tmp/x", target: .headless(agent: .claude, sessionID: UUID()))
        try store.save(good)
        try Data("not json".utf8).write(to: dir.appendingPathComponent("bad.json"))
        #expect(try store.loadAll() == [good])
    }

    @Test("a deleted board is gone on the next load")
    func delete() throws {
        let store = BoardStore(directory: try scratch())
        let board = Board(name: "canvas", cwd: "/tmp/x", target: .headless(agent: .claude, sessionID: UUID()))
        try store.save(board)
        try store.delete(id: board.id)
        #expect(try store.loadAll().isEmpty)
    }
}
