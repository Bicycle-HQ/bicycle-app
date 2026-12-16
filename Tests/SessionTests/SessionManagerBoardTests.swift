import Foundation
import Testing
@testable import Base
@testable import Runtime
@testable import Decide
@testable import Stage
@testable import Work
@testable import TestSupport

// VOI-82: boards through SessionManager — create, persist, select.

@MainActor
@Suite("SessionManager — boards")
struct SessionManagerBoardTests {

    private func scratchStore() throws -> BoardStore {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sm-boards-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return BoardStore(directory: dir)
    }

    @Test("creating a board persists it and selects it")
    func createPersistsAndSelects() throws {
        let store = try scratchStore()
        let manager = SessionManager(boardStore: store)
        let board = manager.createBoard(name: "canvas", cwd: "/tmp/x", target: .headless(agent: .claude, sessionID: UUID(uuidString: "00000000-0000-4000-8000-00000000a004")!))
        #expect(manager.boards == [board])
        #expect(manager.selectedSessionID == board.id.uuidString)
        #expect(try store.loadAll() == [board])
    }

    @Test("boards saved by a previous run are loaded on start")
    func boardsSurviveRelaunch() throws {
        let store = try scratchStore()
        let board = Board(name: "old", cwd: "/tmp/x", target: .headless(agent: .claude, sessionID: UUID(uuidString: "00000000-0000-4000-8000-00000000a004")!))
        try store.save(board)
        // No loadBoards() call: boards must be present straight out of init,
        // before any view body runs — see SessionManager.init for why.
        let manager = SessionManager(boardStore: store)
        #expect(manager.boards == [board])
    }

    @Test("a board id is a valid selection — the refresh guard must not revoke it")
    func boardSelectionIsHeld() throws {
        // VOI-83's bug, one level up: the guard tested membership of the
        // LIVE session list, so anything else selected was revoked on the
        // next tick. A board is never in that list by construction.
        let manager = SessionManager(boardStore: try scratchStore())
        let board = manager.createBoard(name: "canvas", cwd: "/tmp/x", target: .headless(agent: .claude, sessionID: UUID(uuidString: "00000000-0000-4000-8000-00000000a004")!))
        #expect(manager.isValidSelection(board.id.uuidString))
        #expect(!manager.isValidSelection("not-a-board-not-a-session"))
    }

    @Test("selectedBoard resolves the selection when it names a board, and only then")
    func selectedBoardResolves() throws {
        let manager = SessionManager(boardStore: try scratchStore())
        #expect(manager.selectedBoard == nil)
        let board = manager.createBoard(name: "canvas", cwd: "/tmp/x", target: .headless(agent: .claude, sessionID: UUID(uuidString: "00000000-0000-4000-8000-00000000a004")!))
        #expect(manager.selectedBoard == board)
        manager.selectedSessionID = "something-else"
        #expect(manager.selectedBoard == nil)
    }

    @Test("a store that cannot write surfaces as a log entry, not a silent no-op")
    func failedSaveIsReported() throws {
        // A directory that is a FILE: createDirectory inside save() throws.
        let blocker = FileManager.default.temporaryDirectory
            .appendingPathComponent("sm-boards-blocked-\(UUID().uuidString)")
        try Data("x".utf8).write(to: blocker)
        let manager = SessionManager(boardStore: BoardStore(directory: blocker))
        _ = manager.createBoard(name: "canvas", cwd: "/tmp/x", target: .headless(agent: .claude, sessionID: UUID(uuidString: "00000000-0000-4000-8000-00000000a004")!))
        #expect(manager.log.contains { $0.title.contains("Board") && $0.kind == .failure })
    }

    // MARK: - Selection resolves through the board

    @Test("selecting a headless board makes its synthetic session the selected session")
    func selectedSessionForAHeadlessBoard() throws {
        let manager = SessionManager(boardStore: try scratchStore())
        let template = Board.headless(name: "fresh", cwd: "/repo", agent: .claude)
        let board = manager.createBoard(name: template.name, cwd: template.cwd, target: template.target)
        #expect(manager.selectedSession?.cwd == "/repo")
        #expect(manager.selectedSession?.kind == "headless")
        #expect(manager.selectedBoard == board)
    }

    // MARK: - The voice conversation follows the same resolution

    @Test("switching to a different board ends the conversation")
    func adifferentBoardEndsTheConversation() throws {
        let manager = SessionManager(boardStore: try scratchStore())
        let first = manager.createBoard(name: "canvas", cwd: "/repo",
                                        target: .headless(agent: .claude, sessionID: UUID()))
        let other = manager.createBoard(name: "other", cwd: "/elsewhere",
                                        target: .headless(agent: .claude, sessionID: UUID()))
        #expect(VoiceSessionBinding.shouldEndConversation(
            boundTo: first.sessionID, nowSelected: manager.sessionID(forSelection: other.id.uuidString)
        ), "the other board is a different conversation")
    }

    @Test("nothing selected resolves to nothing")
    func nilSelectionResolvesToNil() throws {
        let manager = SessionManager(boardStore: try scratchStore())
        #expect(manager.sessionID(forSelection: nil) == nil)
    }

    // MARK: - Conversation memory

    @Test("a headless board's synthetic session is scoped to that board, not to a bare session")
    func headlessConversationScopeIsTheBoard() throws {
        // A headless board's conversation would otherwise be remembered
        // against a session id nothing else in the app knows about.
        let manager = SessionManager(boardStore: try scratchStore())
        let template = Board.headless(name: "fresh", cwd: "/repo", agent: .claude)
        let board = manager.createBoard(name: template.name, cwd: template.cwd, target: template.target)
        guard let session = manager.session(for: board) else {
            Issue.record("headless board did not resolve"); return
        }
        #expect(manager.conversationScope(for: session)
                == .board(id: board.id, sessionID: session.sessionID))
    }

    // MARK: - Harness

    @Test("a headless board's harness can be changed and the choice persists")
    func harnessChangePersists() throws {
        let store = try scratchStore()
        let manager = SessionManager(boardStore: store)
        let template = Board.headless(name: "fresh", cwd: "/repo", agent: .claude)
        let board = manager.createBoard(name: template.name, cwd: template.cwd, target: template.target)

        manager.changeHarness(of: board, to: .codex)

        guard case let .headless(agent, pinned) = try #require(manager.boards.first).target else {
            Issue.record("changing a harness must keep the board headless")
            return
        }
        #expect(agent == .codex)
        #expect(pinned.uuidString.lowercased() == board.sessionID,
                "changing the harness must not create a different board conversation")
        #expect(try store.loadAll().first?.target == manager.boards.first?.target)
        #expect(manager.lookupVerb(forSessionID: board.sessionID) == .codex,
                "dispatch routing must come from the stored board harness")
    }

    @Test("the boards offered a new default are the headless ones on another harness")
    func boardsOfferedANewDefault() throws {
        let manager = SessionManager(boardStore: try scratchStore())
        let onCodex = manager.createBoard(name: "a", cwd: "/a", target: .headless(agent: .codex, sessionID: UUID()))
        _ = manager.createBoard(name: "b", cwd: "/b", target: .headless(agent: .opencode, sessionID: UUID()))
        let onClaude = manager.createBoard(name: "c", cwd: "/c", target: .headless(agent: .claude, sessionID: UUID()))

        #expect(manager.boardsNotUsing(.opencode).map(\.id) == [onCodex.id, onClaude.id])
    }

    @Test("moving every board to a harness persists each and leaves the rest alone")
    func movingBoardsToAHarness() throws {
        let store = try scratchStore()
        let manager = SessionManager(boardStore: store)
        let pinned = UUID()
        _ = manager.createBoard(name: "a", cwd: "/a", target: .headless(agent: .codex, sessionID: pinned))
        _ = manager.createBoard(name: "b", cwd: "/b", target: .headless(agent: .opencode, sessionID: UUID()))

        manager.moveBoards(to: .opencode)

        #expect(manager.boardsNotUsing(.opencode).isEmpty)
        #expect(try store.loadAll().allSatisfy {
            if case .headless(.opencode, _) = $0.target { true } else { false }
        })
        #expect(manager.boards.first?.target == .headless(agent: .opencode, sessionID: pinned),
                "moving must keep the board's pinned conversation")
    }

    @Test("a saved default that already differs is offered, and a refusal of that default is not asked again")
    func offerWhenTheDefaultAlreadyDiffers() throws {
        let manager = SessionManager(boardStore: try scratchStore())
        _ = manager.createBoard(name: "geui", cwd: "/geui", target: .headless(agent: .codex, sessionID: UUID()))
        _ = manager.createBoard(name: "test2", cwd: "/test2", target: .headless(agent: .cursor, sessionID: UUID()))

        #expect(manager.boardsToOfferMoving(to: .cursor, declined: nil).map(\.name) == ["geui"])
        #expect(manager.boardsToOfferMoving(to: .cursor, declined: .claude).map(\.name) == ["geui"])
        #expect(manager.boardsToOfferMoving(to: .cursor, declined: .cursor).isEmpty)
        #expect(manager.boardsToOfferMoving(to: .codex, declined: nil).map(\.name) == ["test2"])
    }

    // MARK: - Naming (VOI-29)
    //
    // Sessions are labelled `<dirname>-XX` — `skills-3e`, `skills-ad` — so two
    // in one repo are indistinguishable, and picking the wrong one dispatches
    // into the wrong work. Now that boards are the sidebar, the fix lands on
    // board names: a board the person did not name gets one, from the
    // transcript's own title when there is one and from the conversation
    // otherwise. A name the person TYPED is never overwritten.

    @Test("renaming persists, and says whose name it now is")
    func renamePersists() throws {
        let store = try scratchStore()
        let manager = SessionManager(boardStore: store)
        let board = manager.createBoard(name: "repo", cwd: "/repo",
                                        target: .headless(agent: .claude, sessionID: UUID(uuidString: "00000000-0000-4000-8000-00000000a004")!), autoNamed: true)
        manager.rename(board: board, to: "YouTube transcription for gbrain", auto: false)
        #expect(manager.boards.first?.name == "YouTube transcription for gbrain")
        #expect(manager.boards.first?.autoNamed == false, "a name typed by a person is theirs from now on")
        #expect(try store.loadAll().first?.name == "YouTube transcription for gbrain")
        #expect(manager.boards.first?.id == board.id, "renaming is not a new board")
    }

    @Test("an automatic rename never overwrites a name the person typed")
    func autoRenameRefusesAUserName() throws {
        let manager = SessionManager(boardStore: try scratchStore())
        let board = manager.createBoard(name: "the important one", cwd: "/repo",
                                        target: .headless(agent: .claude, sessionID: UUID(uuidString: "00000000-0000-4000-8000-00000000a004")!), autoNamed: false)
        manager.rename(board: board, to: "something the model thought of", auto: true)
        #expect(manager.boards.first?.name == "the important one")
    }

    @Test("createBoard carries autoNamed through to the store")
    func autoNamedIsPersistedAtCreation() throws {
        let store = try scratchStore()
        let manager = SessionManager(boardStore: store)
        _ = manager.createBoard(name: "repo", cwd: "/repo",
                                target: .headless(agent: .claude, sessionID: UUID(uuidString: "00000000-0000-4000-8000-00000000a004")!), autoNamed: true)
        #expect(try store.loadAll().first?.autoNamed == true)
    }

    // MARK: - considerAutoName

    /// Enough of a ledger to answer "has anyone said anything here".
    private final class StubLedger: ConversationLedger, @unchecked Sendable {
        var turns: [ConversationMessage] = []
        func recordTurn(_ scope: ConversationScope, speaker: JournalEvent.Speaker, text: String) throws {}
        func recordEnded(_ scope: ConversationScope, by: JournalEvent.Speaker) throws {}
        func recentTurns(_ scope: ConversationScope, count: Int) throws -> [ConversationMessage] {
            Array(turns.suffix(count))
        }
        func allTurns(_ scope: ConversationScope) throws -> [ConversationMessage] { turns }
        func latestSummary(_ scope: ConversationScope) throws -> ConversationSummary? { nil }
        func recordSummary(_ scope: ConversationScope, summary: ConversationSummary) throws {}
        func unsummarisedTokens(_ scope: ConversationScope) throws -> Int { 0 }
    }

    /// Counts calls from the namer's background queue.
    private final class NamerCalls: @unchecked Sendable {
        private let lock = NSLock()
        private var _count = 0
        func bump() { lock.lock(); _count += 1; lock.unlock() }
        var count: Int { lock.lock(); defer { lock.unlock() }; return _count }
    }

    private func waitFor(_ condition: @MainActor () -> Bool, timeout: TimeInterval = 5) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return condition()
    }

    @Test("a board the person named is never renamed automatically, whatever is available")
    func userNamedBoardIsLeftAlone() async throws {
        let manager = SessionManager(boardStore: try scratchStore())
        let calls = NamerCalls()
        manager.boardNamer = { _ in calls.bump(); return "a model name" }
        manager.conversationLedger = { let l = StubLedger(); l.turns = [.init(role: .user, text: "hi")]; return l }()
        let board = manager.createBoard(name: "the important one", cwd: "/repo",
                                        target: .headless(agent: .claude, sessionID: UUID(uuidString: "00000000-0000-4000-8000-00000000a004")!), autoNamed: false)

        manager.considerAutoName(board: board)
        _ = await waitFor({ false }, timeout: 0.3)
        #expect(manager.boards.first?.name == "the important one")
        #expect(calls.count == 0, "not even asked — this board's name is settled")
    }

    @Test("an auto-named headless board is named from its conversation")
    func headlessBoardIsNamedByTheModel() async throws {
        let manager = SessionManager(boardStore: try scratchStore())
        let calls = NamerCalls()
        manager.boardNamer = { turns in
            calls.bump()
            return turns.contains { $0.text.contains("transcribe") } ? "Video transcription" : nil
        }
        let ledger = StubLedger()
        ledger.turns = [.init(role: .user, text: "can you transcribe this video for me")]
        manager.conversationLedger = ledger
        let template = Board.headless(name: "repo", cwd: "/repo", agent: .claude)
        let board = manager.createBoard(name: template.name, cwd: template.cwd,
                                        target: template.target, autoNamed: true)

        manager.considerAutoName(board: board)
        #expect(await waitFor { manager.boards.first?.name == "Video transcription" })
        #expect(calls.count == 1)
    }

    @Test("with nothing said yet, nothing is asked — a board no one has talked to costs nothing")
    func noTurnsMeansNoNamerCall() async throws {
        let manager = SessionManager(boardStore: try scratchStore())
        let calls = NamerCalls()
        manager.boardNamer = { _ in calls.bump(); return "a model name" }
        manager.conversationLedger = StubLedger()
        let template = Board.headless(name: "repo", cwd: "/repo", agent: .claude)
        let board = manager.createBoard(name: template.name, cwd: template.cwd,
                                        target: template.target, autoNamed: true)

        manager.considerAutoName(board: board)
        _ = await waitFor({ false }, timeout: 0.3)
        #expect(calls.count == 0)
        #expect(manager.boards.first?.name == "repo")
    }

    @Test("the namer is asked at most three times per board per launch")
    func namerRunsAtMostThreeTimesPerBoard() async throws {
        // Every recorded turn calls this. Without the guard, a conversation of
        // twenty turns would be twenty haiku calls for one sidebar row. Three,
        // not one, since a generic answer is now thrown away and retried.
        let manager = SessionManager(boardStore: try scratchStore())
        let calls = NamerCalls()
        manager.boardNamer = { _ in calls.bump(); return nil }
        let ledger = StubLedger()
        ledger.turns = [.init(role: .user, text: "can you transcribe this video for me")]
        manager.conversationLedger = ledger
        let template = Board.headless(name: "repo", cwd: "/repo", agent: .claude)
        let board = manager.createBoard(name: template.name, cwd: template.cwd,
                                        target: template.target, autoNamed: true)

        for _ in 0..<8 {
            manager.considerAutoName(board: board)
            _ = await waitFor({ false }, timeout: 0.05)
        }
        #expect(await waitFor { calls.count >= 3 })
        _ = await waitFor({ false }, timeout: 0.3)
        #expect(calls.count == 3)
    }

    @Test("a board already carrying a real name is left alone even when it is auto-named")
    func aRealNameIsNotReplaced() async throws {
        // `autoNamed` stays true after an automatic rename, so the guard that
        // stops a second rename cannot be `autoNamed` alone — it is whether
        // the current name is still a DEFAULT.
        let manager = SessionManager(boardStore: try scratchStore())
        let calls = NamerCalls()
        manager.boardNamer = { _ in calls.bump(); return "a second model name" }
        let ledger = StubLedger()
        ledger.turns = [.init(role: .user, text: "hello")]
        manager.conversationLedger = ledger
        let template = Board.headless(name: "Video transcription", cwd: "/repo", agent: .claude)
        let board = manager.createBoard(name: template.name, cwd: template.cwd,
                                        target: template.target, autoNamed: true)

        manager.considerAutoName(board: board)
        _ = await waitFor({ false }, timeout: 0.3)
        #expect(manager.boards.first?.name == "Video transcription")
        #expect(calls.count == 0)
    }

    @Test("a `<dirname>-XX` session label counts as no name at all — it is the whole bug")
    func sessionLabelIsADefaultName() async throws {
        let manager = SessionManager(boardStore: try scratchStore())
        let calls = NamerCalls()
        manager.boardNamer = { _ in calls.bump(); return "Skill pack review" }
        let ledger = StubLedger()
        ledger.turns = [.init(role: .user, text: "go through the skill pack and tell me what is stale")]
        manager.conversationLedger = ledger
        let board = manager.createBoard(name: "skills-3e", cwd: "/Users/x/skills",
                                        target: .headless(agent: .claude, sessionID: UUID(uuidString: "00000000-0000-4000-8000-00000000a004")!), autoNamed: true)

        manager.considerAutoName(board: board)
        #expect(await waitFor { manager.boards.first?.name == "Skill pack review" })
    }

    @Test("two triggers at once ask the namer once")
    func overlappingTriggersAskOnce() async throws {
        let manager = SessionManager(boardStore: try scratchStore())
        let calls = NamerCalls()
        manager.boardNamer = { _ in calls.bump(); return nil }
        let ledger = StubLedger()
        ledger.turns = [.init(role: .user, text: "can you transcribe this video for me")]
        manager.conversationLedger = ledger
        let template = Board.headless(name: "repo", cwd: "/repo", agent: .claude)
        let board = manager.createBoard(name: template.name, cwd: template.cwd,
                                        target: template.target, autoNamed: true)

        manager.considerAutoName(board: board)
        manager.userTurnWritten(boardID: board.id)
        _ = await waitFor({ false }, timeout: 0.3)
        #expect(calls.count == 1)
    }

    @Test("the journal's user-turn signal is what triggers naming")
    func userTurnWrittenTriggersNaming() async throws {
        let manager = SessionManager(boardStore: try scratchStore())
        manager.boardNamer = { _ in "Video transcription" }
        let ledger = StubLedger()
        ledger.turns = [.init(role: .user, text: "can you transcribe this video for me")]
        manager.conversationLedger = ledger
        let template = Board.headless(name: "repo", cwd: "/repo", agent: .claude)
        let board = manager.createBoard(name: template.name, cwd: template.cwd,
                                        target: template.target, autoNamed: true)

        manager.userTurnWritten(boardID: board.id)
        #expect(await waitFor { manager.boards.first?.name == "Video transcription" })
    }

    @Test("a user turn for a board this manager does not hold names nothing")
    func userTurnForUnknownBoardNamesNothing() async throws {
        let manager = SessionManager(boardStore: try scratchStore())
        let calls = NamerCalls()
        manager.boardNamer = { _ in calls.bump(); return "a model name" }
        let ledger = StubLedger()
        ledger.turns = [.init(role: .user, text: "hello")]
        manager.conversationLedger = ledger
        _ = manager.createBoard(name: "repo", cwd: "/repo",
                                target: .headless(agent: .claude, sessionID: UUID()), autoNamed: true)

        manager.userTurnWritten(boardID: UUID())
        _ = await waitFor({ false }, timeout: 0.3)
        #expect(calls.count == 0)
    }

    // MARK: - Renaming anywhere (2026-08-30)
    //
    // The owner, on the second hand-run: "Can you also give ability to rename
    // the board or session names?" A board carries its own name; an ARCHIVED
    // session does not — its name arrived inside an outcome card, written by
    // Claude Code — so a person's own word for one is kept beside the boards.

    @Test("renaming a board to nothing is refused — a nameless row is worse than a wrong name")
    func renameToBlankIsRefused() throws {
        let manager = SessionManager(boardStore: try scratchStore())
        let board = manager.createBoard(name: "canvas", cwd: "/repo",
                                        target: .headless(agent: .claude, sessionID: UUID(uuidString: "00000000-0000-4000-8000-00000000a004")!), autoNamed: true)
        manager.rename(board: board, to: "   ", auto: false)
        #expect(manager.boards.first?.name == "canvas")
        #expect(manager.boards.first?.autoNamed == true, "a refused rename changes nothing at all")
    }

    @Test("an alias round-trips through its own store and survives a relaunch")
    func aliasRoundTrips() throws {
        let store = try scratchStore()
        let manager = SessionManager(boardStore: store)
        manager.setAlias("The migration run", forSessionID: "exited-1")
        #expect(manager.alias(forSessionID: "exited-1") == "The migration run")

        let relaunched = SessionManager(boardStore: store)
        #expect(relaunched.alias(forSessionID: "exited-1") == "The migration run")
    }

    @Test("an empty alias is refused; nil is how one is cleared")
    func aliasEmptyRefusedNilClears() throws {
        let manager = SessionManager(boardStore: try scratchStore())
        manager.setAlias("The migration run", forSessionID: "exited-1")
        manager.setAlias("  ", forSessionID: "exited-1")
        #expect(manager.alias(forSessionID: "exited-1") == "The migration run",
                "blank is a slip of the keyboard, not an instruction")
        manager.setAlias(nil, forSessionID: "exited-1")
        #expect(manager.alias(forSessionID: "exited-1") == nil)
    }

    @Test("an alias replaces the name an archive row is rendered with")
    func aliasShowsInArchiveSessions() throws {
        let manager = SessionManager(boardStore: try scratchStore(),
                                     outcomeStore: SeededOutcomeStore(cards: [
                                        "exited-1": [card(sessionID: "exited-1", name: "canvas-mac-ad")],
                                     ]))
        manager.outcomes.loadFromDisk()
        #expect(manager.archiveSessions.map(\.name) == ["canvas-mac-ad"])
        manager.setAlias("The migration run", forSessionID: "exited-1")
        #expect(manager.archiveSessions.map(\.name) == ["The migration run"])
    }

    // MARK: - A board's session is never also an archive row (2026-08-30)

    @Test("a board's own session id never appears in Archive — one thing, one row")
    func boardSessionsAreNotArchiveRows() throws {
        // The second hand-run showed the headless board AND `0c9a39c5 ·
        // Exited Aug 30 3:40 PM` — the same conversation, twice, because the
        // pinned id is not in the live session list and so looked archived.
        let pinned = UUID()
        let pinnedID = pinned.uuidString.lowercased()
        let manager = SessionManager(boardStore: try scratchStore(),
                                     outcomeStore: SeededOutcomeStore(cards: [
                                        pinnedID: [card(sessionID: pinnedID, name: "canvas-mac-ad")],
                                        "00000000-0000-4000-8000-00000000a001": [card(sessionID: "00000000-0000-4000-8000-00000000a001", name: "canvas-mac-3e")],
                                        "someone-else": [card(sessionID: "someone-else", name: "skills-7f")],
                                     ]))
        manager.outcomes.loadFromDisk()
        let board = manager.createBoard(name: "fresh", cwd: "/repo",
                                        target: .headless(agent: .claude, sessionID: pinned))
        _ = manager.createBoard(name: "second", cwd: "/repo", target: .headless(agent: .claude, sessionID: UUID(uuidString: "00000000-0000-4000-8000-00000000a001")!))

        #expect(manager.archiveSessions.map(\.sessionID) == ["someone-else"],
                "both boards' pinned ids are board rows")
        #expect(manager.isValidSelection(board.id.uuidString), "the board is still selectable")
    }

    @Test("a selection naming a board's now-hidden archive id resolves to the board")
    func hiddenArchiveSelectionResolvesToItsBoard() throws {
        let manager = SessionManager(boardStore: try scratchStore())
        // The board in question is deliberately NOT the first: falling back to
        // `boards.first` is exactly the behaviour this replaces.
        let first = manager.createBoard(name: "other", cwd: "/elsewhere", target: .headless(agent: .claude, sessionID: UUID(uuidString: "00000000-0000-4000-8000-00000000a004")!))
        let template = Board.headless(name: "fresh", cwd: "/repo", agent: .claude)
        let board = manager.createBoard(name: template.name, cwd: template.cwd, target: template.target)
        #expect(first.id != board.id)

        #expect(manager.replacementSelection(for: board.sessionID) == board.id.uuidString,
                "the row the person was looking at is the board, not nothing")
        #expect(manager.replacementSelection(for: "nothing-at-all") == manager.boards.first?.id.uuidString)
    }

    // MARK: - The namer waits for something worth naming (2026-08-30)

    @Test("a greeting is not worth naming a board after")
    func greetingsAreNotNamed() async throws {
        // The hand-run: "hello" / "Hi there! I'm Claude Code..." produced
        // "New Conversation" in the sidebar. Nothing had happened yet.
        let manager = SessionManager(boardStore: try scratchStore())
        let calls = NamerCalls()
        manager.boardNamer = { _ in calls.bump(); return "New Conversation" }
        let ledger = StubLedger()
        ledger.turns = [.init(role: .user, text: "hello"), .init(role: .assistant, text: "Hi there!")]
        manager.conversationLedger = ledger
        let template = Board.headless(name: "repo", cwd: "/repo", agent: .claude)
        let board = manager.createBoard(name: template.name, cwd: template.cwd,
                                        target: template.target, autoNamed: true)

        manager.considerAutoName(board: board)
        _ = await waitFor({ false }, timeout: 0.3)
        #expect(calls.count == 0, "not even asked")
        #expect(manager.boards.first?.name == "repo")
    }

    @Test("a six-word brief is worth naming a board after")
    func aSubstantiveTurnIsNamed() async throws {
        let manager = SessionManager(boardStore: try scratchStore())
        let ledger = StubLedger()
        ledger.turns = [.init(role: .user, text: "hi"),
                        .init(role: .user, text: "add a hello file containing the word hi")]
        manager.conversationLedger = ledger
        manager.boardNamer = { turns in
            turns.contains { $0.text.contains("hello file") } ? "Hello file scratch" : nil
        }
        let template = Board.headless(name: "repo", cwd: "/repo", agent: .claude)
        let board = manager.createBoard(name: template.name, cwd: template.cwd,
                                        target: template.target, autoNamed: true)

        manager.considerAutoName(board: board)
        #expect(await waitFor { manager.boards.first?.name == "Hello file scratch" })
    }

    @Test("a generic name is thrown away, the default kept, and a second attempt allowed")
    func genericNamesAreRefused() async throws {
        let manager = SessionManager(boardStore: try scratchStore())
        let calls = NamerCalls()
        manager.boardNamer = { _ in calls.bump(); return "New Conversation" }
        let ledger = StubLedger()
        ledger.turns = [.init(role: .user, text: "add a hello file containing the word hi")]
        manager.conversationLedger = ledger
        let template = Board.headless(name: "repo", cwd: "/repo", agent: .claude)
        let board = manager.createBoard(name: template.name, cwd: template.cwd,
                                        target: template.target, autoNamed: true)

        manager.considerAutoName(board: board)
        #expect(await waitFor { calls.count == 1 })
        _ = await waitFor({ false }, timeout: 0.3)
        #expect(manager.boards.first?.name == "repo", "the default is better than a label that says nothing")

        manager.boardNamer = { _ in calls.bump(); return "Hello file scratch" }
        manager.considerAutoName(board: board)
        #expect(await waitFor { manager.boards.first?.name == "Hello file scratch" })
    }

    // MARK: - A departure Canvas caused itself is not a death (2026-08-30)

    // MARK: - Deleting a board (VOI-104)

    @Test("a deleted board leaves the sidebar, the disk, and the next launch")
    func deleteRemovesTheBoardEverywhere() throws {
        let store = try scratchStore()
        let manager = SessionManager(boardStore: store, outcomeStore: PurgingOutcomeStore())
        let keep = manager.createBoard(name: "keep", cwd: "/repo", target: .headless(agent: .claude, sessionID: UUID(uuidString: "00000000-0000-4000-8000-00000000a007")!))
        let doomed = manager.createBoard(name: "doomed", cwd: "/repo", target: .headless(agent: .claude, sessionID: UUID(uuidString: "00000000-0000-4000-8000-00000000a008")!))

        manager.deleteBoard(doomed)

        #expect(manager.boards == [keep])
        #expect(try store.loadAll() == [keep])
        // The relaunch, in one line: a fresh manager over the same directory.
        #expect(SessionManager(boardStore: store, outcomeStore: PurgingOutcomeStore()).boards == [keep])
    }

    @Test("deleting the selected board selects the most recently created one left")
    func deleteSelectsTheNewestRemaining() throws {
        let manager = SessionManager(boardStore: try scratchStore(), outcomeStore: PurgingOutcomeStore())
        let oldest = manager.createBoard(name: "oldest", cwd: "/r", target: .headless(agent: .claude, sessionID: UUID(uuidString: "00000000-0000-4000-8000-00000000a007")!))
        let newest = manager.createBoard(name: "newest", cwd: "/r", target: .headless(agent: .claude, sessionID: UUID(uuidString: "00000000-0000-4000-8000-00000000a008")!))
        let doomed = manager.createBoard(name: "doomed", cwd: "/r", target: .headless(agent: .claude, sessionID: UUID()))
        #expect(manager.selectedSessionID == doomed.id.uuidString, "precondition: the new board is selected")

        manager.deleteBoard(doomed)

        #expect(manager.selectedSessionID == newest.id.uuidString)
        #expect(manager.selectedSessionID != oldest.id.uuidString)
    }

    @Test("deleting the last board leaves the empty state, not a selection naming nothing")
    func deleteTheLastBoard() throws {
        let manager = SessionManager(boardStore: try scratchStore(), outcomeStore: PurgingOutcomeStore())
        let only = manager.createBoard(name: "only", cwd: "/r", target: .headless(agent: .claude, sessionID: UUID(uuidString: "00000000-0000-4000-8000-00000000a007")!))
        manager.deleteBoard(only)
        #expect(manager.boards.isEmpty)
        #expect(manager.selectedSessionID == nil)
    }

    @Test("deleting a board that is not selected leaves the selection alone")
    func deleteDoesNotStealTheSelection() throws {
        let manager = SessionManager(boardStore: try scratchStore(), outcomeStore: PurgingOutcomeStore())
        let other = manager.createBoard(name: "other", cwd: "/r", target: .headless(agent: .claude, sessionID: UUID(uuidString: "00000000-0000-4000-8000-00000000a007")!))
        let selected = manager.createBoard(name: "selected", cwd: "/r", target: .headless(agent: .claude, sessionID: UUID(uuidString: "00000000-0000-4000-8000-00000000a008")!))
        manager.deleteBoard(other)
        #expect(manager.selectedSessionID == selected.id.uuidString)
    }

    @Test("live work is stopped before anything is removed from disk")
    func liveWorkStopsFirst() throws {
        // The order is the point. A look-up still running against a board
        // whose journal has just been emptied would journal its answer into
        // a board that no longer exists, and a live conversation would keep
        // writing turns onto a deleted history.
        let steps = Steps()
        let runner: LookupCoordinator.Runner = { _, _, token, _, _, _ in
            while !token.isCancelled { usleep(20_000) }
            return .failure(.cancelled)
        }
        let lookups = LookupCoordinator(runner: runner)
        let purge = SpyPurgeLedger(steps: steps)
        let manager = SessionManager(boardStore: try scratchStore(), outcomeStore: PurgingOutcomeStore(),
                                     lookups: lookups)
        manager.purgeLedger = purge
        manager.endConversationForSession = { _ in steps.note("conversation ended") }
        let runEvents = RunEventSpy(observing: lookups)
        defer { withExtendedLifetime(runEvents) {} }
        runEvents.onCancelled = { _ in steps.note("lookup cancelled") }

        let board = manager.createBoard(name: "b", cwd: "/r", target: .headless(agent: .claude, sessionID: UUID(uuidString: "00000000-0000-4000-8000-00000000a007")!))
        let run = lookups.start(brief: "who calls X", cwd: "/r", parentSessionID: "00000000-0000-4000-8000-00000000a007",
                                scope: .board(id: board.id, sessionID: "00000000-0000-4000-8000-00000000a007"))
        let elsewhere = lookups.start(brief: "unrelated", cwd: "/r", parentSessionID: "other",
                                      scope: .session(id: "other"))

        manager.deleteBoard(board)

        #expect(lookups.runs.first { $0.id == run.id }?.state == .cancelled)
        #expect(lookups.runs.first { $0.id == elsewhere.id }?.state != .cancelled,
                "a look-up in another scope is none of this board's business")
        #expect(steps.taken == ["lookup cancelled", "conversation ended", "journal purged"])
    }

    @Test("the board record is deleted LAST, so a crash mid-purge leaves something to retry")
    func theBoardRecordGoesLast() throws {
        let store = try scratchStore()
        let manager = SessionManager(boardStore: store, outcomeStore: PurgingOutcomeStore())
        let board = manager.createBoard(name: "b", cwd: "/r", target: .headless(agent: .claude, sessionID: UUID(uuidString: "00000000-0000-4000-8000-00000000a007")!))
        let record = store.directory.appendingPathComponent("\(board.id.uuidString).json")
        #expect(FileManager.default.fileExists(atPath: record.path), "precondition: it is on disk")

        let purge = SpyPurgeLedger(steps: Steps())
        var recordStillThere = false
        purge.duringPurge = { recordStillThere = FileManager.default.fileExists(atPath: record.path) }
        manager.purgeLedger = purge

        manager.deleteBoard(board)

        #expect(recordStillThere, "the board record must outlive every artifact purge")
        #expect(!FileManager.default.fileExists(atPath: record.path), "and then go")
    }

    @Test("a store that fails is logged, and every other store still runs")
    func aFailingStoreDoesNotStopTheRest() throws {
        let store = try scratchStore()
        let cards = PurgingOutcomeStore()
        let manager = SessionManager(boardStore: store, outcomeStore: cards)
        let purge = SpyPurgeLedger(steps: Steps())
        purge.failure = PurgeFailure()
        manager.purgeLedger = purge

        let board = manager.createBoard(name: "b", cwd: "/r", target: .headless(agent: .claude, sessionID: UUID(uuidString: "00000000-0000-4000-8000-00000000a007")!))
        manager.deleteBoard(board)

        #expect(manager.log.contains { $0.kind == .failure && $0.title.contains("Board") })
        #expect(cards.purged == ["00000000-0000-4000-8000-00000000a007"], "the card store still ran after the journal refused")
        #expect(manager.boards.isEmpty)
        #expect(try store.loadAll().isEmpty)
    }

    @Test("the board's outcome cards, alias, pane state and canvas registration go with it")
    func everythingCanvasStoredGoesToo() throws {
        let cards = PurgingOutcomeStore()
        let registry = CanvasCoordinatorRegistry()
        // A scratch domain, never `.standard`: the suite runs in parallel and
        // the pane keys are a global namespace.
        let suite = "voi104-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let manager = SessionManager(boardStore: try scratchStore(), outcomeStore: cards)
        manager.canvasRegistry = registry
        manager.paneDefaults = defaults

        let board = manager.createBoard(name: "b", cwd: "/r", target: .headless(agent: .claude, sessionID: UUID(uuidString: "00000000-0000-4000-8000-00000000a007")!))
        manager.setAlias("my name for it", forSessionID: "00000000-0000-4000-8000-00000000a007")
        registry.updateSummary("two boxes and an arrow", for: board.id)
        defaults.set(true, forKey: BoardPaneStorage.transcriptShownKey(boardID: board.id))

        manager.deleteBoard(board)

        #expect(cards.purged == ["00000000-0000-4000-8000-00000000a007"])
        #expect(manager.alias(forSessionID: "00000000-0000-4000-8000-00000000a007") == nil)
        #expect(registry.summary(for: board.id) == nil)
        #expect(defaults.object(forKey: BoardPaneStorage.transcriptShownKey(boardID: board.id)) == nil)
    }

    @Test("a deleted board forgets its activity too, and leaves another board's runs alone")
    func deleteForgetsTheActivityLedger() throws {
        // VOI-103 made a board's activity durable; VOI-104 has to be the
        // thing that ends it. Without this the scrollback of a board nobody
        // can name any more would sit in the ledger forever, and — because
        // `restoreBoardActivity` replays by board id — would be re-read at
        // every launch for a board that is not there.
        let ledger = InMemoryBoardActivity()
        let recorder = ActivityRecorder(ledger: ledger)
        let manager = SessionManager(boardStore: try scratchStore(), outcomeStore: PurgingOutcomeStore())
        manager.boardActivity = recorder

        let doomed = manager.createBoard(name: "doomed", cwd: "/r", target: .headless(agent: .claude, sessionID: UUID(uuidString: "00000000-0000-4000-8000-00000000a007")!))
        let keep = manager.createBoard(name: "keep", cwd: "/r", target: .headless(agent: .claude, sessionID: UUID(uuidString: "00000000-0000-4000-8000-00000000a008")!))
        recorder.record(Self.finishedRun(board: doomed.id, session: "00000000-0000-4000-8000-00000000a007", brief: "who calls X"))
        recorder.record(Self.finishedRun(board: keep.id, session: "00000000-0000-4000-8000-00000000a008", brief: "who calls Y"))
        // The recorder writes on a queue of its own; this is the wait.
        recorder.drain()
        #expect(recorder.runs(boardID: doomed.id).count == 1, "precondition: it had activity")
        #expect(recorder.runs(boardID: keep.id).count == 1, "precondition: so did the other one")

        manager.deleteBoard(doomed)

        #expect(recorder.runs(boardID: doomed.id).isEmpty)
        #expect(recorder.runs(boardID: keep.id).count == 1,
                "another board's scrollback is not this board's to forget")
    }

    /// One complete run's worth of facts — started and ended, so restoring
    /// from it produces a run that is already terminal.
    private static func finishedRun(board: UUID, session: String, brief: String) -> [ActivityAppend] {
        let run = UUID()
        let island = "working-\(run.uuidString.prefix(4))"
        func at(_ offset: Double) -> Date { Date(timeIntervalSince1970: 1_800_000_000 + offset) }
        return [
            ActivityAppend(boardID: board, sessionID: session, runID: run, islandID: island, at: at(0),
                           fact: .runStarted(brief: brief, verb: "claude", cwd: "/r",
                                             parentIslandID: nil, parentRule: "")),
            ActivityAppend(boardID: board, sessionID: session, runID: run, islandID: island, at: at(1),
                           fact: .runEnded(rule: "answered", text: "it does")),
        ]
    }

    @Test("deleting a board Canvas does not have is a no-op")
    func deletingAStrangerDoesNothing() throws {
        let manager = SessionManager(boardStore: try scratchStore(), outcomeStore: PurgingOutcomeStore())
        let mine = manager.createBoard(name: "mine", cwd: "/r", target: .headless(agent: .claude, sessionID: UUID(uuidString: "00000000-0000-4000-8000-00000000a007")!))
        let stranger = Board(name: "not mine", cwd: "/r", target: .headless(agent: .claude, sessionID: UUID()))

        manager.deleteBoard(stranger)

        #expect(manager.boards == [mine])
        #expect(manager.selectedSessionID == mine.id.uuidString)
    }

    // MARK: - Fixtures for the three suites above

    private func card(sessionID: String, name: String) -> OutcomeCard {
        OutcomeCard(sessionID: sessionID, repoPath: "/repo", sessionName: name,
                    briefExcerpt: "b",
                    window: TurnWindow(transcriptPath: "/t", startOffset: 0, endOffset: 1,
                                       rootUUID: "r", promptID: "p"),
                    dispatchedAt: Date(), stoppedAt: Date(), state: .extracting)
    }
}

/// Hands back a fixed set of cards, so `archiveSessions` can be exercised
/// without a directory of JSON.
private final class SeededOutcomeStore: OutcomeStore, @unchecked Sendable {
    let cards: [String: [OutcomeCard]]
    init(cards: [String: [OutcomeCard]]) { self.cards = cards }
    func load(sessionID: String) throws -> [OutcomeCard] { cards[sessionID] ?? [] }
    func loadRepairingInFlight(sessionID: String) throws -> [OutcomeCard] { cards[sessionID] ?? [] }
    @discardableResult func upsert(_ card: OutcomeCard) throws -> [OutcomeCard] { cards[card.sessionID] ?? [] }
    func loadAll() throws -> ([String: [OutcomeCard]], [StoreError]) { (cards, []) }
    @discardableResult func quarantine(sessionID: String) throws -> URL { URL(fileURLWithPath: "/dev/null") }
    @discardableResult func purge(sessionID: String) throws -> Int { cards[sessionID]?.count ?? 0 }
}

/// An ordered log the delete tests assert against: what a board's deletion
/// did, in the order it did it. `@unchecked Sendable` with a lock because the
/// look-up runner's thread and the main actor both write to it.
private final class Steps: @unchecked Sendable {
    private let lock = NSLock()
    private var _taken: [String] = []
    var taken: [String] { lock.lock(); defer { lock.unlock() }; return _taken }
    func note(_ step: String) { lock.lock(); _taken.append(step); lock.unlock() }
}

private struct PurgeFailure: Error, LocalizedError {
    var errorDescription: String? { "the ledger refused" }
}

/// Stands in for the journal. Records that it was asked, in order, and can
/// refuse — which is the half of the contract that says one failing store
/// must not stop the others.
private final class SpyPurgeLedger: BoardPurgeLedger, @unchecked Sendable {
    let steps: Steps
    var failure: Error?
    /// Run while the purge is "in progress", so a test can observe what was
    /// still on disk at that moment.
    var duringPurge: (() -> Void)?
    private(set) var asked: [UUID] = []

    init(steps: Steps) { self.steps = steps }

    func purge(boardID: UUID, sessionID: String) throws -> BoardPurge {
        asked.append(boardID)
        duringPurge?()
        steps.note("journal purged")
        if let failure { throw failure }
        return BoardPurge(rows: 7, canvasObjects: 3)
    }
}

/// `SeededOutcomeStore` with nothing seeded, kept separate so a test can ask
/// only "was this session's card file purged?".
private final class PurgingOutcomeStore: OutcomeStore, @unchecked Sendable {
    private let lock = NSLock()
    private var _purged: [String] = []
    var purged: [String] { lock.lock(); defer { lock.unlock() }; return _purged }

    func load(sessionID: String) throws -> [OutcomeCard] { [] }
    func loadRepairingInFlight(sessionID: String) throws -> [OutcomeCard] { [] }
    @discardableResult func upsert(_ card: OutcomeCard) throws -> [OutcomeCard] { [] }
    func loadAll() throws -> ([String: [OutcomeCard]], [StoreError]) { ([:], []) }
    @discardableResult func quarantine(sessionID: String) throws -> URL { URL(fileURLWithPath: "/dev/null") }
    @discardableResult func purge(sessionID: String) throws -> Int {
        lock.lock(); _purged.append(sessionID); lock.unlock(); return 0
    }
}
