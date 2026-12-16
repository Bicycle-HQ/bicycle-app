import Foundation
import Testing
@testable import Base
@testable import Work

// A headless board has no socket, so `send`/`dispatchVoiceBrief` cannot
// inject a brief into a terminal session. Both route to `lookUp` instead
// (VOI-140), which mints a working island and authors the answer. The
// separate `claude -p` / `codex exec` work lane that used to sit here was
// removed in VOI-190: nothing called it any more, and its tests were
// asserting a runner the live route never reaches.

@MainActor
@Suite("SessionManager — headless boards")
struct SessionManagerHeadlessWorkTests {

    private func scratchStore() throws -> BoardStore {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sm-headless-work-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return BoardStore(directory: dir)
    }

    /// A lookup runner that never spawns: it fails at once, so a test can see
    /// that the lane was entered without waiting on a child process.
    private static let inertRunner: LookupCoordinator.Runner = { _, _, _, _, _, _ in
        .failure(.launchFailed("inert test runner"))
    }

    /// A manager whose hook status is pinned, so correlation tests do not
    /// depend on whether this machine happens to have the Stop hook installed.
    private func manager(hook: StopHookInstaller.Status = .installed) throws -> SessionManager {
        let manager = SessionManager(boardStore: try scratchStore(),
                                     lookups: LookupCoordinator(runner: Self.inertRunner))
        manager.hookStatusProbe = { hook }
        return manager
    }

    /// A ledger that hands back a set of open dispatches at construction, so
    /// a test can build the state a crash leaves behind without one.
    private final class RehydratingLedger: DispatchLedger, @unchecked Sendable {
        var open: [String: [PendingDispatch]] = [:]
        private let lock = NSLock()
        private var _abandoned: [String] = []
        var abandoned: [String] { lock.lock(); defer { lock.unlock() }; return _abandoned }

        func recordSent(_ scope: ConversationScope, dispatch: PendingDispatch) throws {}
        func recordCorrelated(_ scope: ConversationScope, token: String, cardID: UUID,
                              promptID: String, window: TurnWindow) throws {}
        func recordAbandoned(_ scope: ConversationScope, token: String, reason: String) throws {
            lock.lock(); _abandoned.append(token); lock.unlock()
        }
        func openDispatches() throws -> [String: [PendingDispatch]] { open }
    }

    private func headlessBoard(on manager: SessionManager, agent: Board.Agent = .claude,
                               cwd: String = "/repo") -> (Board, AgentSession) {
        let template = Board.headless(name: "fresh", cwd: cwd, agent: agent)
        let board = manager.createBoard(name: template.name, cwd: template.cwd, target: template.target)
        return (board, manager.session(for: board)!)
    }

    // MARK: - Routing

    @Test("a headless board's Stop event is the completion of its own work, not Canvas noise")
    func headlessBoardIsNotFiltered() throws {
        let manager = try manager()
        let (board, _) = headlessBoard(on: manager)
        #expect(!manager.isCanvasOwned(sessionID: board.sessionID),
                "the board's turn finishing IS the outcome the pane is waiting for")
    }

    /// The voice half of VOI-140. A spoken brief on a headless board goes
    /// down the same lookup lane a typed one does; there is no second work
    /// primitive behind it any more.
    @Test("a voice brief on a headless board starts a lookup in the board's directory")
    func voiceBriefStartsALookup() async throws {
        let manager = try manager()
        let (board, _) = headlessBoard(on: manager, cwd: "/repo/thing")

        manager.run(BoardJob(boardID: board.id, words: ["add a rate limiter"]))

        let runs = manager.lookups.runs
        #expect(runs.count == 1, "the brief never reached the lookup lane")
        #expect(runs.first?.brief == "add a rate limiter")
        #expect(runs.first?.cwd == "/repo/thing")
        #expect(runs.first?.verb == .claude, "the board's own agent is the one that answers")
    }

    @Test("a voice brief on a Codex headless board runs the lookup on codex")
    func voiceBriefOnCodexUsesCodex() async throws {
        let manager = try manager()
        let (board, _) = headlessBoard(on: manager, agent: .codex)

        manager.run(BoardJob(boardID: board.id, words: ["add a rate limiter"]))

        #expect(manager.lookups.runs.first?.verb == .codex)
    }

    // MARK: - Recovery of dispatches a previous launch left open (VOI-88)

    /// A Codex board's run died with Canvas. Nothing will ever complete it —
    /// there is no Stop event coming, and unlike a Claude board the work is
    /// not still going on in a session Canvas can rejoin. Leaving it in the
    /// Working list "still awaiting" is a spinner that will spin until it
    /// expires fifteen minutes later.
    @Test("a Codex dispatch left open by a previous launch is closed at startup, and says why")
    func codexOrphanIsClosedAtLaunch() throws {
        let store = try scratchStore()
        let ledger = RehydratingLedger()
        let board = Board.headless(name: "codexboard", cwd: "/repo", agent: .codex)
        try store.save(board)
        ledger.open = [board.sessionID: [PendingDispatch(brief: "a long job", token: "tok-old",
                                                         dispatchedAt: Date().addingTimeInterval(-60),
                                                         transcriptOffset: 0, boardID: board.id)]]

        let manager = SessionManager(boardStore: store, dispatchLedger: ledger)
        manager.hookStatusProbe = { .installed }

        #expect(manager.pendingDispatches(for: board.sessionID).isEmpty,
                "nothing can finish a run whose process died with the app")
        #expect(manager.awaiting[board.sessionID]?.isEmpty ?? true)
        guard let row = manager.log.first(where: { $0.kind == .failure }) else {
            Issue.record("no failure row: \(manager.log.map(\.title))"); return
        }
        #expect(row.title.contains("codexboard"))
        #expect(row.detail.contains("a long job"))
        #expect(ledger.abandoned.contains("tok-old"), "the journal has to agree, or the next launch re-awaits it")
    }

    /// The Claude half of the same launch must keep its existing behaviour:
    /// that session may still be running, and its Stop event may still be in
    /// the spool waiting to be drained.
    @Test("a Claude dispatch left open by a previous launch is still awaited, not closed")
    func claudeOrphanIsStillAwaited() throws {
        let store = try scratchStore()
        let ledger = RehydratingLedger()
        let board = Board.headless(name: "claudeboard", cwd: "/repo", agent: .claude)
        try store.save(board)
        ledger.open = [board.sessionID: [PendingDispatch(brief: "a long job", token: "tok-old",
                                                         dispatchedAt: Date().addingTimeInterval(-60),
                                                         transcriptOffset: 0, boardID: board.id)]]

        let manager = SessionManager(boardStore: store, dispatchLedger: ledger)
        #expect(manager.pendingDispatches(for: board.sessionID).count == 1)
        #expect(manager.log.contains { $0.title.contains("before this launch") })
        #expect(ledger.abandoned.isEmpty)
    }

    // MARK: - Sending

    @Test("canSend is true for a headless board — it has no socket but it can work")
    func canSendForHeadless() throws {
        let manager = try manager()
        let (board, _) = headlessBoard(on: manager)
        manager.selectedSessionID = board.id.uuidString
        manager.brief = "add a rate limiter"
        #expect(manager.canSend)
    }

    // MARK: - A typed brief takes the lookup lane (VOI-140)

    /// What the typed-brief lane was handed.
    private final class LaneBox {
        var takes: [(brief: String, verb: LookupVerb, sessionID: String)] = []
    }

    private func watchLane(on manager: SessionManager) -> LaneBox {
        let lane = LaneBox()
        manager.typedBriefTakesLookupLane = { brief, verb, session in
            lane.takes.append((brief, verb, session.sessionID))
        }
        return lane
    }

    /// The hand run of 2026-09-13: a typed brief on a headless board showed
    /// as an Activity row, ran for three minutes and left nothing behind.
    /// `claude -p` answered and the headless lane discarded the answer,
    /// because its outcome was `Void`. The lookup lane is the one that mints a
    /// working island and authors the answer, and a spoken brief with the
    /// same words already takes it.
    @Test("a typed brief on a headless board takes the lookup lane")
    func typedBriefTakesTheLookupLane() throws {
        let manager = try manager()
        let lane = watchLane(on: manager)
        let (board, _) = headlessBoard(on: manager)
        manager.selectedSessionID = board.id.uuidString
        manager.brief = "  explain the architecture  "

        manager.send()

        #expect(lane.takes.count == 1)
        #expect(lane.takes.first?.brief == "explain the architecture", "trimmed, as the socket path trims it")
        #expect(lane.takes.first?.verb == .claude)
        #expect(lane.takes.first?.sessionID == board.sessionID)
        #expect(manager.pendingDispatches(for: board.sessionID).isEmpty,
                "nothing was dispatched yet — the sheet has not been confirmed")
    }

    @Test("a typed brief on a Codex headless board takes the lane on codex")
    func typedBriefOnCodexTakesCodex() throws {
        let manager = try manager()
        let lane = watchLane(on: manager)
        let (board, _) = headlessBoard(on: manager, agent: .codex)
        manager.selectedSessionID = board.id.uuidString
        manager.brief = "explain the architecture"

        manager.send()

        #expect(lane.takes.first?.verb == .codex, "the board's own agent is the one that answers")
    }

    // MARK: - A typed transcript message is a voice turn (VOI-222)

    /// The hand run behind VOI-222: a typed "hi" in the transcript went down
    /// the lookup lane, started an agent run and minted an island. Without an
    /// image it is a turn for the voice model; with one it keeps the lookup
    /// lane, because the board's agent is what can open the file.
    @Test("VOI-222: a typed transcript message goes to the voice model; one with an image takes the lookup lane")
    func typedTranscriptMessageIsAVoiceTurn() throws {
        let manager = try manager()
        let lane = watchLane(on: manager)
        final class Turns { var sent: [(text: String, sessionID: String)] = [] }
        let turns = Turns()
        manager.typedTurn = { text, session in turns.sent.append((text, session.sessionID)) }
        manager.typedTurnsAvailable = { _ in true }
        let (board, session) = headlessBoard(on: manager)

        manager.sendTranscriptMessage("  hi  ", to: session)
        #expect(turns.sent.map(\.text) == ["hi"])
        #expect(turns.sent.first?.sessionID == board.sessionID)
        #expect(lane.takes.isEmpty, "a typed hi starts no agent run")

        let typedSession = manager.typedTurnSession(for: board)
        #expect(typedSession.sessionID == board.sessionID)
        #expect(manager.canSendTranscriptMessage(to: typedSession))
        // The run a typed turn starts carries its lane from creation.
        #expect(manager.lookUp("find the bug", from: session, lane: .typed).lane == .typed)
        #expect(manager.lookUp("find another bug", from: session).lane == .spoken)
        manager.typedTurnsAvailable = { _ in false }
        #expect(manager.canSendTranscriptMessage(to: typedSession),
                "with no voice route the board's agent still takes the message")
    }

    /// The sheet can be cancelled, and the words were typed by hand. Clearing
    /// the box at send time would eat them with nothing to show for it, so
    /// the box holds the text until the dispatch actually goes out.
    @Test("the typed brief stays in the box until the dispatch sheet confirms it")
    func typedBriefStaysInTheBox() throws {
        let manager = try manager()
        _ = watchLane(on: manager)
        let (board, _) = headlessBoard(on: manager)
        manager.selectedSessionID = board.id.uuidString
        manager.brief = "explain the architecture"

        manager.send()

        #expect(manager.brief == "explain the architecture")
    }

    // MARK: - The monitor (task 4)

    @Test("a board's cwd is resolvable from its pinned session id")
    func cwdForBoardSessionID() throws {
        let manager = try manager()
        let (board, _) = headlessBoard(on: manager, cwd: "/repo/board")
        #expect(manager.cwd(forSessionID: board.sessionID) == "/repo/board")

        #expect(manager.cwd(forSessionID: "nobody") == nil)
    }

    // MARK: - One policy, one place (2026-08-30)

    /// The third hand-run had two policies running in one launch: the gate
    /// read `VoiceTuningSettings.dispatchPolicy` and the broker did not read
    /// anything at all — it kept the `.confirmWrites` its initialiser
    /// defaults to. So a person who had chosen "let the agent judge" watched
    /// reversible work go without a question (the gate, correctly) and was
    /// then asked about a `mkdir` anyway (the broker, under a policy nobody
    /// picked). Two answers to one setting is worse than either answer.
    @Test("the broker's policy follows the settings the app hands the manager")
    func brokerPolicyFollowsTheSettings() throws {
        let manager = try manager()
        #expect(manager.permissions.policy == .confirmWrites,
                "the default is still what Canvas did before the setting existed")

        manager.applyVoiceTuning(VoiceTuningSettings(firstChunkCharacters: 40,
                                                     dispatchPolicy: .agentDecides))
        #expect(manager.permissions.policy == .agentDecides)

        // Applied again, live: Settings can change while a launch is running,
        // and the broker reads its policy at the moment a request arrives.
        manager.applyVoiceTuning(VoiceTuningSettings(firstChunkCharacters: 40,
                                                     dispatchPolicy: .confirmEverything))
        #expect(manager.permissions.policy == .confirmEverything)
    }
}
