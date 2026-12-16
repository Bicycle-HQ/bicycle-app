import Foundation
import Testing
import Base
import RuntimeCore
import KnowledgeBase
import Compose
import Stage
@testable import AssemblyCore

// Cross-host plan, turn context: what the Mac's `readTurnContext` (VoicePipelineFactory) reads per turn, next
// to what the engine's `voiceTurnSpec` context reads, for the parts the web has too: the board record after
// the person drew on the whiteboard, the person's selection on the whiteboard, and the background work still
// running. Portable (linked into PortableTests): it runs under wasm too.
@Suite("Core input parity: the turn's context", .serialized)
@MainActor
struct CoreInputParityTurnContextTests {

    init() {
        CoreParityTests.useTemporarySupport()
    }

    /// Runs that stay open until the test ends them.
    final class OpenRuns: AgentRunner, @unchecked Sendable {
        private let lock = NSLock()
        private var streams: [UUID: AsyncThrowingStream<RunEventRecord, Error>.Continuation] = [:]

        func start(_ brief: AgentBrief) async throws -> UUID { UUID() }

        func events(_ id: UUID, after cursor: RunCursor?) -> AsyncThrowingStream<RunEventRecord, Error> {
            AsyncThrowingStream { continuation in
                lock.lock(); streams[id] = continuation; lock.unlock()
            }
        }

        func cancel(_ id: UUID) async {}

        func send(_ event: RunEvent, to id: UUID) {
            lock.lock(); let stream = streams[id]; lock.unlock()
            stream?.yield(RunEventRecord(cursor: RunCursor(0), event: event))
            stream?.finish()
        }

        func isFollowing(_ id: UUID) -> Bool {
            lock.lock(); defer { lock.unlock() }
            return streams[id] != nil
        }
    }

    /// No network, and no complaint: an agent's answer becomes an island, whose author would call out; these
    /// tests read only the context.
    struct QuietNetwork: HTTPClient {
        func send(_ request: HTTPRequest) async throws -> HTTPResponse { HTTPResponse(status: 599) }
    }

    static func engine(agents: (any AgentRunner)? = nil,
                       models: CoreParityTests.CannedModels = CoreParityTests.CannedModels(
                           reply: CoreParityTests.reply)) -> BicycleEngine {
        var capabilities = CoreParityTests.capabilities(models: models, http: QuietNetwork())
        capabilities.agents = agents
        return CoreAssembler.make(capabilities: capabilities)
    }

    /// The Mac's prompt for this board: `readTurnContext`'s reads, laid out by `VoiceContext.assemble` with
    /// the board's record.
    static func macPrompt(_ engine: BicycleEngine, board: UUID, inFlight: String? = nil) throws -> String {
        let coordinator = try #require(engine.surfaces.coordinator(for: board))
        let record = BoardContextProvider(registry: engine.surfaces.registry).record(for: board)
        return try VoiceContext(store: FactStore()).assemble(
            sessionID: BicycleEngine.sessionID(for: board), inFlight: inFlight,
            sketchSelection: coordinator.sketchSelectionForPrompt, boardID: board, boardContext: record,
            guide: CoreAssembler.guideBlock(boardID: board),
            capabilityLine: CoreAssembler.capabilityLine(engine.capabilities.flags)).prompt
    }

    static func enginePrompt(_ engine: BicycleEngine, board: UUID) -> String {
        engine.turnContext(boardID: board)().prompt
    }

    /// The sketch page's messages, as the web forwards them.
    static func page(_ engine: BicycleEngine, board: UUID, _ message: JSONValue) async throws {
        let sketch = try #require(engine.surfaces.coordinator(for: board)?.sketchIslandID)
        await engine.handle(.islandAction(islandID: sketch, action: message, boardID: board))
    }

    /// A box labelled "Cache", drawn by hand: no stamp, so the lift mints `user-rect-1` for it.
    static let drawnBox: JSONValue = [
        "type": "change", "appStateVersion": 1,
        "elements": [
            ["id": "rect-1", "type": "rectangle", "x": 100, "y": 100, "width": 160, "height": 80,
             "boundElements": [["id": "text-1", "type": "text"]]],
            ["id": "text-1", "type": "text", "x": 120, "y": 130, "width": 60, "height": 20,
             "text": "Cache", "containerId": "rect-1"],
        ],
    ]

    /// Waits for the coordinator's lift, which runs off the page message.
    static func waitForNode(_ engine: BicycleEngine, board: UUID, id: String) async throws {
        for _ in 0..<500 {
            if engine.surfaces.coordinator(for: board)?.document[id] != nil { return }
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    /// The turn-start step's flush (`BoardContextProvider.flushNarration`), which both hosts run before the
    /// context is read: the person's edits wait in the coalescer for `DeltaCoalescer.quietWindow` otherwise.
    static func flush(_ engine: BicycleEngine, board: UUID) async {
        _ = await engine.surfaces.coordinator(for: board)?.flushNarration()
    }

    @Test("a board the person drew on: the drawing is in the record and the prompt is the same on both hosts")
    func drawnBoardPrompt() async throws {
        let engine = Self.engine()
        let board = UUID()
        engine.openBoard(board)
        try await Self.page(engine, board: board, ["type": "ready"])
        try await Self.page(engine, board: board, Self.drawnBox)
        try await Self.waitForNode(engine, board: board, id: "user-rect-1")
        await Self.flush(engine, board: board)

        let node = engine.surfaces.coordinator(for: board)?.document["user-rect-1"]
        #expect(node?.kind == .node && node?.author == .user, "the page's change was lifted as the person's node")
        let record = BoardContextProvider(registry: engine.surfaces.registry).record(for: board)
        #expect(!record.changes.events.isEmpty, "the person's drawing is a change in the record")

        let mac = try Self.macPrompt(engine, board: board)
        let web = Self.enginePrompt(engine, board: board)
        #expect(web.contains("Cache"), "the drawn box reaches the engine's prompt")
        #expect(mac == web, "first difference: \(Self.firstDifference(mac, web))")
        await engine.finish()
    }

    @Test("a typed turn right after a drawing hears of it: the engine runs the Mac's turn-start step")
    func typedTurnFlushesTheDrawing() async throws {
        let models = CoreParityTests.CannedModels(reply: CoreParityTests.reply)
        let engine = Self.engine(models: models)
        let board = UUID()
        engine.openBoard(board)
        try await Self.page(engine, board: board, ["type": "ready"])
        try await Self.page(engine, board: board, Self.drawnBox)
        try await Self.waitForNode(engine, board: board, id: "user-rect-1")
        // Asked inside the coalescer's quiet window: only the turn-start flush puts the box in this turn's changes.
        await engine.handle(.userText(text: "What did I just draw?", boardID: board))
        _ = await CoreParityTests.collect(engine) { received in
            received.contains { if case .turnState(.off) = $0 { true } else { false } }
        }
        let bodies = models.replyCalls.map { String(decoding: $0.request.body ?? Data(), as: UTF8.self) }
        #expect(bodies.contains { $0.contains("You added Cache.") },
                "the voice model is told what the person just drew")
        await engine.finish()
    }

    @Test("a selection on the whiteboard reaches the turn on both hosts, and clears")
    func sketchSelectionPrompt() async throws {
        let engine = Self.engine()
        let board = UUID()
        engine.openBoard(board)
        try await Self.page(engine, board: board, ["type": "ready"])
        try await Self.page(engine, board: board, Self.drawnBox)
        try await Self.waitForNode(engine, board: board, id: "user-rect-1")
        // main.jsx: `postToHost({ type: "selection", ids, elementIds })`.
        try await Self.page(engine, board: board,
                            ["type": "selection", "ids": ["user-rect-1"], "elementIds": ["rect-1"]])

        let line = "Selected on the sketch: Cache (user-rect-1)"
        let mac = try Self.macPrompt(engine, board: board)
        let web = Self.enginePrompt(engine, board: board)
        #expect(mac.contains(line), "the Mac's prompt names the selection")
        #expect(web.contains(line), "the engine's prompt names the selection")
        #expect(mac == web, "first difference: \(Self.firstDifference(mac, web))")

        try await Self.page(engine, board: board, ["type": "selection", "ids": [], "elementIds": []])
        #expect(!Self.enginePrompt(engine, board: board).contains(line), "a cleared selection leaves the turn")
        await engine.finish()
    }

    @Test("an agent run still open is the turn's in-flight block, as the Mac's digest renders it")
    func inFlightPrompt() async throws {
        let runs = OpenRuns()
        let engine = Self.engine(agents: runs)
        let board = UUID()
        engine.openBoard(board)
        let id = UUID()
        let brief = "Task: find where the cache is cleared\nContext: the person asked on the board"
        let started = Date()
        let agentRuns = try #require(engine.agentRuns)
        agentRuns.started(id, board: board, brief: brief)

        let run = WorkRun(id: id, brief: brief, cwd: "", parentSessionID: nil, verb: .claude,
                          scope: .board(id: board, sessionID: BicycleEngine.sessionID(for: board)),
                          startedAt: started, state: .running, taskID: id)
        let digest = try #require(InFlightDigest.summary(lookups: [run], dispatches: [], now: started))
        #expect(digest.contains("running 0s: find where the cache is cleared"))

        let mac = try Self.macPrompt(engine, board: board, inFlight: digest)
        let web = Self.enginePrompt(engine, board: board)
        #expect(web.contains(digest), "the engine's prompt carries the running run")
        #expect(mac == web, "first difference: \(Self.firstDifference(mac, web))")
        #expect(!Self.enginePrompt(engine, board: UUID()).contains("In flight right now"),
                "another board's turn does not see this board's run")

        // It answers: the block says it came back, as the Mac's does for `answeredWindow`.
        for _ in 0..<500 where !runs.isFollowing(id) { try await Task.sleep(for: .milliseconds(2)) }
        runs.send(.answered(WebAgentRuns.placeholder(id), LookupAnswer(spoken: "It is cleared on logout.",
                                                                        detail: "AuthStore.logout clears it.")),
                  to: id)
        var answered = ""
        for _ in 0..<500 {
            answered = Self.enginePrompt(engine, board: board)
            if answered.contains("answered") { break }
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(answered.contains("send_to_session (Claude), answered 0s ago: find where the cache is cleared"))
        await engine.finish()
    }

    /// Where two prompts first part, as `CoreInputParityTests` says it (that suite is Mac only).
    static func firstDifference(_ a: String, _ b: String) -> String {
        let x = Array(a), y = Array(b)
        var i = 0
        while i < min(x.count, y.count), x[i] == y[i] { i += 1 }
        if i == x.count && i == y.count { return "none" }
        let window = { (s: [Character]) in String(s[max(0, i - 40)..<min(s.count, i + 80)]) }
        return "at \(i) of \(x.count)/\(y.count): mac «\(window(x))» engine «\(window(y))»"
    }
}
