import Foundation
import Testing
import CanvasAssembly
@testable import Base
@testable import Runtime
@testable import KnowledgeBase
@testable import Stage
@testable import TestSupport

/// `TestSupport`'s `waitUntil` takes a closure a `@MainActor` test cannot
/// form — its own closure is main-actor-isolated and that function is
/// nonisolated, so the compiler refuses to send it. This is the same poll
/// over a `@Sendable` condition, which is what the interruption tests need:
/// they read lock-guarded fakes and actors, never main-actor state.
func waitUntilSendable(_ seconds: TimeInterval = 3, _ condition: @Sendable @escaping () async -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
        if await condition() { return true }
        try? await Task.sleep(nanoseconds: 2_000_000)
    }
    return await condition()
}

@Suite("CanvasDrawer")
struct CanvasDrawerTests {
    @MainActor
    static func board(
        _ registry: CanvasCoordinatorRegistry,
        sendToPage: @escaping IslandHostRegistry.SendToPage = { _, _ in }
    ) -> (UUID, BoardCanvasCoordinator, JournalCounter) {
        let id = UUID()
        let counter = JournalCounter()
        let c = BoardCanvasCoordinator(boardID: id, sessionID: "s", events: [],
                                       appendEvent: { _ in counter.increment() },
                                       narrationSink: { _ in }, sendToPage: sendToPage)
        registry.register(c, for: id)
        return (id, c, counter)
    }

    /// Collects what the coordinator's hosts hand the (fake) page transport,
    /// so a test can read the focus list off the last scene push.
    @MainActor
    final class PushLog {
        private(set) var collected: [(id: String, message: IslandOutbound)] = []
        func append(_ id: String, _ message: IslandOutbound) { collected.append((id: id, message: message)) }

        /// The `show`/`showMany` messages sent since the most recent
        /// `updateScene`, in order.
        var lastShown: [IslandOutbound] {
            var shown: [IslandOutbound] = []
            for row in collected.reversed() {
                switch row.message {
                case .updateScene: return shown.reversed()
                case .show, .showMany: shown.append(row.message)
                default: break
                }
            }
            return shown.reversed()
        }
    }

    final class JournalCounter: @unchecked Sendable {
        private let lock = NSLock(); private var n = 0
        func increment() { lock.lock(); n += 1; lock.unlock() }
        var count: Int { lock.lock(); defer { lock.unlock() }; return n }
    }

    @Test("draws onto the registered board and reports what it drew")
    @MainActor
    func drawsAndReports() async {
        let registry = CanvasCoordinatorRegistry()
        let (id, c, counter) = Self.board(registry)
        // `board()`'s own `open()` mints the board's default islands (a
        // journaled write each) before the draw ever runs — the baseline a
        // fresh board carries regardless of this task. The draw's own
        // contribution is measured as growth from that baseline, not as an
        // absolute count from zero.
        let baseline = counter.count
        let drawer = CanvasDrawer(registry: registry, boardID: id)
        let outcome = await drawer.draw([
            DrawOperation(op: "create_node", id: "auth", label: "Auth"),
            DrawOperation(op: "create_node", id: "store", label: "Store"),
            DrawOperation(op: "connect", from: "auth", to: "store"),
        ])
        #expect(outcome.wrote)
        #expect(outcome.sentence == "The diagram now shows Auth, Store.")
        #expect(c.document["auth"] != nil); #expect(c.document["edge:auth->store"] != nil)
        #expect(counter.count - baseline == 3)
    }

    @Test("no board open → nothing written, and the sentence says so")
    @MainActor
    func noBoardOpen() async {
        let drawer = CanvasDrawer(registry: CanvasCoordinatorRegistry(), boardID: UUID())
        let outcome = await drawer.draw([DrawOperation(op: "create_node", id: "a", label: "A")])
        #expect(!outcome.wrote)
        #expect(outcome.sentence == "No canvas is open for this board, so nothing was drawn.")
    }

    @Test("no board id at all (a bare session) → nothing written")
    @MainActor
    func noBoardID() async {
        let drawer = CanvasDrawer(registry: CanvasCoordinatorRegistry(), boardID: nil)
        let outcome = await drawer.draw([DrawOperation(op: "create_node", id: "a", label: "A")])
        #expect(!outcome.wrote)
    }

    @Test("an empty batch writes nothing — the honesty path costs zero writes")
    @MainActor
    func emptyBatchWritesNothing() async {
        let registry = CanvasCoordinatorRegistry()
        let (id, _, counter) = Self.board(registry)
        let baseline = counter.count
        let outcome = await CanvasDrawer(registry: registry, boardID: id).draw([])
        #expect(!outcome.wrote); #expect(counter.count == baseline)
        #expect(outcome.sentence == "Nothing to draw.")
    }

    @Test("skipped operations are named in the sentence")
    @MainActor
    func skippedAreNamed() async {
        let registry = CanvasCoordinatorRegistry()
        // `board()` registers the coordinator only weakly (see
        // `CanvasCoordinatorRegistry`'s own doc comment): discarding it here
        // as `_` would let it deallocate the moment `board()` returns, and
        // the draw below would find no board open. `c` is kept alive by
        // staying bound for the rest of the test, even though nothing reads
        // it again.
        let (id, c, _) = Self.board(registry)
        let outcome = await CanvasDrawer(registry: registry, boardID: id).draw([
            DrawOperation(op: "create_node", id: "auth", label: "Auth"),
            DrawOperation(op: "connect", from: "auth", to: "ghost"),
        ])
        _ = c
        #expect(outcome.wrote)
        #expect(outcome.sentence == "The diagram now shows Auth. Some relationships could not be drawn.")
    }

    @Test("model-created components reflow into ranks when their relationships arrive later")
    @MainActor
    func delayedRelationshipsReflowUntouchedModelComponents() async {
        let registry = CanvasCoordinatorRegistry()
        let (id, canvas, _) = Self.board(registry)
        let drawer = CanvasDrawer(registry: registry, boardID: id)

        _ = await drawer.draw([
            DrawOperation(op: "create_node", id: "capture", label: "Capture"),
            DrawOperation(op: "create_node", id: "route", label: "Route"),
            DrawOperation(op: "create_node", id: "speak", label: "Speak"),
        ])
        #expect(canvas.document["capture"]!.frame.minY == canvas.document["route"]!.frame.minY,
                "without relationships, the initial placement is a row")

        _ = await drawer.draw([
            DrawOperation(op: "connect", from: "capture", to: "route"),
            DrawOperation(op: "connect", from: "route", to: "speak"),
        ])

        #expect(canvas.document["capture"]!.frame.minY < canvas.document["route"]!.frame.minY)
        #expect(canvas.document["route"]!.frame.minY < canvas.document["speak"]!.frame.minY,
                "relationships arriving after the nodes must turn the row into a readable graph")
    }

    @Test("a component positioned by the person is never reflowed by later relationships")
    @MainActor
    func delayedRelationshipsPreserveUserPosition() async {
        let registry = CanvasCoordinatorRegistry()
        let (id, canvas, _) = Self.board(registry)
        let drawer = CanvasDrawer(registry: registry, boardID: id)
        _ = await drawer.draw([
            DrawOperation(op: "create_node", id: "capture", label: "Capture"),
            DrawOperation(op: "create_node", id: "route", label: "Route"),
        ])
        var moved = canvas.document["capture"]!
        moved.frame.origin = BoardPoint(x: 900, y: 700)
        _ = canvas.applyModelWrite(CanvasWrite(
            op: .update(moved), baseRevision: moved.revision, author: .user))

        _ = await drawer.draw([DrawOperation(op: "connect", from: "capture", to: "route")])
        #expect(canvas.document["capture"]!.frame.origin == BoardPoint(x: 900, y: 700))
    }

    @Test("a wholly malformed draw keeps the canvas and speaks one natural failure")
    @MainActor
    func malformedDrawHasNaturalFailure() async {
        let registry = CanvasCoordinatorRegistry()
        let (id, c, counter) = Self.board(registry)
        let baseline = counter.count
        let outcome = await CanvasDrawer(registry: registry, boardID: id).draw([
            DrawOperation(op: "create_node", label: "Clipboard"),
            DrawOperation(op: "create_node", label: "Voice model"),
            DrawOperation(op: "connect"),
        ])

        #expect(!outcome.wrote)
        #expect(outcome.sentence == "I couldn't extend that diagram correctly, so I kept the existing version.")
        #expect(counter.count == baseline)
        _ = c
    }

    @Test("a batch that is already fully satisfied changes nothing and says so, not as a failure")
    @MainActor
    func alreadySatisfiedBatchChangesNothing() async {
        let registry = CanvasCoordinatorRegistry()
        // Retained for the whole test — see `skippedAreNamed`'s comment on
        // why discarding this into `_` would deallocate the board early.
        let (id, c, counter) = Self.board(registry)
        let drawer = CanvasDrawer(registry: registry, boardID: id)
        _ = await drawer.draw([
            DrawOperation(op: "create_node", id: "auth", label: "Auth"),
            DrawOperation(op: "create_node", id: "store", label: "Store"),
            DrawOperation(op: "connect", from: "auth", to: "store"),
        ])
        let baseline = counter.count
        let outcome = await drawer.draw([DrawOperation(op: "connect", from: "auth", to: "store")])
        #expect(!outcome.wrote)
        #expect(outcome.sentence == "Already on the canvas; nothing changed.")
        #expect(counter.count == baseline)
        _ = c
    }

    @Test("the same id touched twice in one batch still draws — the merged update doesn't kill the batch")
    @MainActor
    func sameIdTwiceInOneBatchStillDraws() async {
        let registry = CanvasCoordinatorRegistry()
        let (id, c, _) = Self.board(registry)
        let drawer = CanvasDrawer(registry: registry, boardID: id)
        _ = await drawer.draw([DrawOperation(op: "create_node", id: "auth", label: "A")])
        let outcome = await drawer.draw([
            DrawOperation(op: "create_node", id: "auth", label: "B"),
            DrawOperation(op: "create_node", id: "store", label: "S"),
            DrawOperation(op: "connect", from: "auth", to: "store"),
        ])
        #expect(outcome.wrote)
        #expect(c.document["store"] != nil)
        #expect(c.document["edge:auth->store"] != nil)
        #expect(c.document["auth"]?.label == "B")
    }

    @Test("clear the board, then draw a new diagram in the same call — the old scene is gone, only the new one remains")
    @MainActor
    func clearThenDrawReplacesTheScene() async {
        let registry = CanvasCoordinatorRegistry()
        let (id, c, _) = Self.board(registry)
        let drawer = CanvasDrawer(registry: registry, boardID: id)

        // A stored scene: sixteen nodes already drawn, nothing else.
        let existing = (1...16).map { DrawOperation(op: "create_node", id: "n\($0)", label: "Node \($0)") }
        _ = await drawer.draw(existing)
        #expect(c.document.objects.values.filter { $0.kind == .node }.count == 16)

        let outcome = await drawer.draw([
            DrawOperation(op: "clear"),
            DrawOperation(op: "create_node", id: "auth", label: "Auth"),
            DrawOperation(op: "create_node", id: "store", label: "Store"),
            DrawOperation(op: "connect", from: "auth", to: "store"),
        ], allowingClear: true)

        #expect(outcome.wrote)
        #expect(outcome.sentence == "The diagram now shows Auth, Store.")
        let nodeIDs = Set(c.document.objects.values.filter { $0.kind == .node }.map(\.id))
        #expect(nodeIDs == ["auth", "store"], "the old sixteen are gone; only the new draw remains")
    }

    @Test("clear is denied by default while the rest of the batch extends the board")
    @MainActor
    func clearIsDeniedByDefault() async {
        let registry = CanvasCoordinatorRegistry()
        let (id, c, _) = Self.board(registry)
        let drawer = CanvasDrawer(registry: registry, boardID: id)
        _ = await drawer.draw([DrawOperation(op: "create_node", id: "existing", label: "Existing")])

        let outcome = await drawer.draw([
            DrawOperation(op: "clear"),
            DrawOperation(op: "create_node", id: "new", label: "New")
        ])

        #expect(outcome.wrote)
        #expect(c.document["existing"] != nil)
        #expect(c.document["new"] != nil)
        #expect(outcome.sentence.contains("kept the existing diagram"))
    }

    @Test("delete removes one node and reports it")
    @MainActor
    func deleteReportsWhatWasDeleted() async {
        let registry = CanvasCoordinatorRegistry()
        let (id, c, _) = Self.board(registry)
        let drawer = CanvasDrawer(registry: registry, boardID: id)
        _ = await drawer.draw([
            DrawOperation(op: "create_node", id: "auth", label: "Auth"),
            DrawOperation(op: "create_node", id: "store", label: "Store"),
            DrawOperation(op: "connect", from: "auth", to: "store"),
        ])
        let outcome = await drawer.draw([DrawOperation(op: "delete", id: "auth")])
        #expect(outcome.wrote)
        #expect(outcome.sentence == "The diagram was updated.", "the node plus the edge it took with it")
        #expect(c.document["auth"] == nil)
        #expect(c.document["edge:auth->store"] == nil)
        #expect(c.document["store"] != nil)
    }

    @Test("a user-moved node keeps its frame across the model's next batch")
    @MainActor
    func userFrameSurvives() async {
        let registry = CanvasCoordinatorRegistry()
        let (id, c, _) = Self.board(registry)
        let drawer = CanvasDrawer(registry: registry, boardID: id)
        _ = await drawer.draw([DrawOperation(op: "create_node", id: "auth", label: "Auth")])
        var moved = c.document["auth"]!
        moved.frame = BoardRect(x: 700, y: 700, width: 180, height: 64)
        _ = c.applyModelWrite(CanvasWrite(op: .update(moved), baseRevision: moved.revision, author: .user))
        _ = await drawer.draw([DrawOperation(op: "create_node", id: "store", label: "Store"),
                               DrawOperation(op: "connect", from: "auth", to: "store")])
        #expect(c.document["auth"]?.frame == BoardRect(x: 700, y: 700, width: 180, height: 64))
        #expect(c.document["store"]!.frame.minY > 700 + 64)
    }

    // MARK: - expand (VOI-44): internals come from the code graph, never from memory

    /// A `CodeGraphQuerying` that answers from a script. Every expand test
    /// states exactly what the graph said, because the whole point of the op
    /// is that nothing the drawer draws comes from anywhere else.
    struct ScriptedGraph: CodeGraphQuerying {
        /// Set for the interruption tests: `resolve` then does not return
        /// until the token it was handed fires, the way a real `entire
        /// graph` child holds the delivery until it is killed.
        final class Blocking: @unchecked Sendable {
            private let lock = NSLock()
            private var _entered = false
            var entered: Bool { lock.lock(); defer { lock.unlock() }; return _entered }
            func enter() { lock.lock(); _entered = true; lock.unlock() }
        }

        /// Counts every question actually put to the graph. An `expand` on a
        /// node whose children are merely hidden must ask nothing, and a
        /// count is the only way to prove a call did not happen.
        final class Calls: @unchecked Sendable {
            private let lock = NSLock(); private var n = 0
            func record() { lock.lock(); n += 1; lock.unlock() }
            var count: Int { lock.lock(); defer { lock.unlock() }; return n }
        }

        var resolution: Result<Resolution, GraphUnavailable> = .success(.none)
        var neighbourhood: Result<[GraphNode], GraphUnavailable> = .success([])
        var blocking: Blocking?
        var calls: Calls?

        func resolve(label: String, cwd: String, cancellation: ProcessRunner.CancelToken?)
            async -> Result<Resolution, GraphUnavailable> {
            calls?.record()
            guard let blocking, let cancellation else { return resolution }
            blocking.enter()
            while !cancellation.isCancelled { try? await Task.sleep(nanoseconds: 2_000_000) }
            return .failure(.cancelled)
        }

        func neighbors(symbol: String, cwd: String, cancellation: ProcessRunner.CancelToken?)
            async -> Result<[GraphNode], GraphUnavailable> {
            calls?.record()
            return neighbourhood
        }
    }

    static func resolved(_ name: String, file: String = "Sources/Auth.swift") -> Resolution {
        .one(ResolvedSymbol(symbol: name, kind: "class", file: file))
    }

    static func neighbour(_ name: String, _ relation: String) -> GraphNode {
        GraphNode(symbol: name, kind: "method", file: "Sources/Auth.swift", relation: relation)
    }

    /// A board with `auth` (label "AuthService") already drawn on it, and a
    /// drawer wired to `graph` — the shape every expand test starts from.
    @MainActor
    static func expandable(_ graph: ScriptedGraph) async -> (BoardCanvasCoordinator, CanvasDrawer) {
        let registry = CanvasCoordinatorRegistry()
        let (id, c, _) = Self.board(registry)
        let drawer = CanvasDrawer(registry: registry, boardID: id, graph: graph)
        _ = await drawer.draw([DrawOperation(op: "create_node", id: "auth", label: "AuthService")])
        return (c, drawer)
    }

    @Test("expand draws the graph's neighbours inside the node, ids namespaced under the parent")
    @MainActor
    func expandDrawsNestedChildren() async {
        let (c, drawer) = await Self.expandable(ScriptedGraph(
            resolution: .success(Self.resolved("AuthService")),
            neighbourhood: .success([
                Self.neighbour("signIn", "member"),
                Self.neighbour("signOut", "member"),
                Self.neighbour("Keychain", "calls"),
            ])
        ))
        let outcome = await drawer.draw([DrawOperation(op: "expand", id: "auth")])
        #expect(outcome.wrote)
        #expect(outcome.sentence == "The diagram now shows the parts inside AuthService.")
        #expect(c.document["auth/signIn"]?.parentID == "auth")
        #expect(c.document["auth/signIn"]?.label == "signIn")
        #expect(c.document["auth/Keychain"] != nil)
        #expect(c.document.objects.values.filter { $0.kind == .edge }.isEmpty,
                "the graph reported no edge among the children, so none was invented")
    }

    @Test("a node drawn in one turn and expanded in the next ends up enclosing its children")
    @MainActor
    func expandGrowsTheNodeAlreadyOnTheCanvas() async {
        let (c, drawer) = await Self.expandable(ScriptedGraph(
            resolution: .success(Self.resolved("AuthService")),
            neighbourhood: .success([Self.neighbour("signIn", "member"), Self.neighbour("signOut", "member")])
        ))
        let before = c.document["auth"]!.frame
        _ = await drawer.draw([DrawOperation(op: "expand", id: "auth")])
        let after = c.document["auth"]!.frame
        #expect(after.origin == before.origin, "the model's write does not move the canvas")
        #expect(after.height > before.height, "the parent grew")
        let children = c.document.objects.values.filter { $0.parentID == "auth" }
        #expect(children.count == 2)
        for child in children { #expect(after.contains(child.frame), "every child is inside its parent") }
    }

    @Test("at most twelve children, members and callees ahead of callers")
    @MainActor
    func expandCapsAndRanksChildren() async {
        var neighbours = (1...6).map { Self.neighbour("caller\($0)", "called_by") }
        neighbours += (1...8).map { Self.neighbour("callee\($0)", "calls") }
        neighbours += (1...2).map { Self.neighbour("member\($0)", "member") }
        let (c, drawer) = await Self.expandable(ScriptedGraph(
            resolution: .success(Self.resolved("AuthService")), neighbourhood: .success(neighbours)
        ))
        let outcome = await drawer.draw([DrawOperation(op: "expand", id: "auth")])
        #expect(outcome.sentence == "The diagram now shows the parts inside AuthService.")
        let drawn = Set(c.document.objects.values.filter { $0.parentID == "auth" }.map(\.id))
        #expect(drawn.count == 12)
        for i in 1...2 { #expect(drawn.contains("auth/member\(i)"), "members come first") }
        for i in 1...8 { #expect(drawn.contains("auth/callee\(i)"), "callees come before callers") }
        #expect(drawn.filter { $0.hasPrefix("auth/caller") }.count == 2, "only the room left over goes to callers")
    }

    @Test("a label the graph does not know draws nothing and the sentence names it")
    @MainActor
    func expandUnresolvedDrawsNothing() async {
        let (c, drawer) = await Self.expandable(ScriptedGraph(resolution: .success(.none)))
        let before = c.document.objects.count
        let outcome = await drawer.draw([DrawOperation(op: "expand", id: "auth")])
        #expect(!outcome.wrote)
        #expect(outcome.sentence == "I can't see inside AuthService: no symbol named AuthService in the graph.")
        #expect(c.document.objects.count == before)
    }

    @Test("an ambiguous label draws nothing and names the candidates")
    @MainActor
    func expandAmbiguousNamesTheCandidates() async {
        let (c, drawer) = await Self.expandable(ScriptedGraph(resolution: .success(.ambiguous([
            ResolvedSymbol(symbol: "AuthService", kind: "class", file: "Sources/Auth.swift"),
            ResolvedSymbol(symbol: "AuthService", kind: "protocol", file: "Sources/Legacy.swift"),
        ]))))
        let before = c.document.objects.count
        let outcome = await drawer.draw([DrawOperation(op: "expand", id: "auth")])
        #expect(!outcome.wrote)
        #expect(outcome.sentence
            == "I can't see inside AuthService: several symbols are called AuthService (Auth.swift, Legacy.swift); say which.")
        #expect(c.document.objects.count == before)
    }

    @Test("no code graph draws nothing and refuses to guess")
    @MainActor
    func expandWithoutAGraphRefusesToGuess() async {
        let (c, drawer) = await Self.expandable(ScriptedGraph(resolution: .failure(.binaryMissing)))
        let before = c.document.objects.count
        let outcome = await drawer.draw([DrawOperation(op: "expand", id: "auth")])
        #expect(!outcome.wrote)
        #expect(outcome.sentence == "The code graph isn't available here, so I won't guess at what's inside AuthService.")
        #expect(c.document.objects.count == before)
    }

    @Test("expanding a node that is already expanded is a no-op that says so")
    @MainActor
    func expandTwiceIsANoOp() async {
        let (c, drawer) = await Self.expandable(ScriptedGraph(
            resolution: .success(Self.resolved("AuthService")),
            neighbourhood: .success([Self.neighbour("signIn", "member")])
        ))
        _ = await drawer.draw([DrawOperation(op: "expand", id: "auth")])
        let after = c.document.objects.count
        let outcome = await drawer.draw([DrawOperation(op: "expand", id: "auth")])
        #expect(!outcome.wrote)
        #expect(outcome.sentence == "AuthService is already expanded.")
        #expect(c.document.objects.count == after)
    }

    /// VOI-44 fix round 2. A cancel stops the BATCH, not just the expand.
    /// The interrupted turn tells the model "nothing was drawn"; committing
    /// the ops that happened to travel beside the expand would make that
    /// sentence false, and the model would redraw what is already there.
    @Test("an interrupted batch commits nothing, not even the ops beside the expand")
    @MainActor
    func interruptedBatchCommitsNothing() async {
        let registry = CanvasCoordinatorRegistry()
        let (id, c, _) = Self.board(registry)
        let blocking = ScriptedGraph.Blocking()
        let drawer = CanvasDrawer(registry: registry, boardID: id,
                                  graph: ScriptedGraph(resolution: .success(Self.resolved("AuthService")),
                                                       blocking: blocking))
        _ = await drawer.draw([DrawOperation(op: "create_node", id: "auth", label: "AuthService")])
        let before = c.document.objects.count

        let token = ProcessRunner.CancelToken()
        async let outcome = drawer.draw([
            DrawOperation(op: "create_node", id: "store", label: "Store"),
            DrawOperation(op: "expand", id: "auth"),
        ], cancellation: token)
        let entered = await waitUntilSendable { blocking.entered }
        #expect(entered, "the graph query is in flight")
        token.cancel()

        let result = await outcome
        #expect(!result.wrote)
        #expect(result.sentence == "The drawing was interrupted; nothing was drawn.")
        #expect(c.document["store"] == nil, "the op beside the expand must not land after the barge-in")
        #expect(c.document.objects.count == before)
    }

    @Test("expanding an id that is not on the canvas draws nothing and says which id")
    @MainActor
    func expandUnknownIDDrawsNothing() async {
        // `c` stays bound for the whole test: the registry holds the
        // coordinator weakly, and dropping it here would close the board.
        let (c, drawer) = await Self.expandable(ScriptedGraph(resolution: .success(Self.resolved("AuthService"))))
        let outcome = await drawer.draw([DrawOperation(op: "expand", id: "ghost")])
        _ = c
        #expect(!outcome.wrote)
        #expect(outcome.sentence == "I can't see inside ghost: there is no node with that id on the canvas.")
    }

    // MARK: - collapse (VOI-44): the way back out of a drill-down

    /// A board with `auth` expanded into `signIn` and `signOut`, the graph
    /// that answered, and the journal counter — the shape every collapse
    /// test starts from.
    @MainActor
    static func expanded(
        calls: ScriptedGraph.Calls? = nil,
        sendToPage: @escaping IslandHostRegistry.SendToPage = { _, _ in }
    ) async -> (BoardCanvasCoordinator, CanvasDrawer, JournalCounter) {
        let registry = CanvasCoordinatorRegistry()
        let (id, c, counter) = Self.board(registry, sendToPage: sendToPage)
        let drawer = CanvasDrawer(registry: registry, boardID: id, graph: ScriptedGraph(
            resolution: .success(Self.resolved("AuthService")),
            neighbourhood: .success([Self.neighbour("signIn", "member"), Self.neighbour("signOut", "member")]),
            calls: calls
        ))
        _ = await drawer.draw([DrawOperation(op: "create_node", id: "auth", label: "AuthService")])
        _ = await drawer.draw([DrawOperation(op: "expand", id: "auth")])
        return (c, drawer, counter)
    }

    @Test("collapse hides everything inside a node, leaves the node itself, and journals one write each")
    @MainActor
    func collapseHidesDescendants() async {
        let (c, drawer, counter) = await Self.expanded()
        let baseline = counter.count

        let outcome = await drawer.draw([DrawOperation(op: "collapse", id: "auth")])
        #expect(outcome.wrote)
        #expect(outcome.sentence == "Collapsed the details inside AuthService.")
        #expect(c.document["auth"]?.hidden == false, "the node itself is not hidden, only what is inside it")
        #expect(c.document["auth/signIn"]?.hidden == true)
        #expect(c.document["auth/signOut"]?.hidden == true)
        #expect(counter.count - baseline == 2, "one journaled write per hidden object, in one batch")
    }

    @Test("expand after collapse shows the same ids again without asking the graph a second time")
    @MainActor
    func expandAfterCollapseAsksTheGraphNothing() async {
        let calls = ScriptedGraph.Calls()
        let (c, drawer, _) = await Self.expanded(calls: calls)
        let asked = calls.count
        #expect(asked > 0, "the first expand did ask the graph")
        let ids = Set(c.document.objects.values.filter { $0.parentID == "auth" }.map(\.id))

        _ = await drawer.draw([DrawOperation(op: "collapse", id: "auth")])
        let outcome = await drawer.draw([DrawOperation(op: "expand", id: "auth")])

        #expect(outcome.wrote)
        #expect(outcome.sentence == "Showed the details inside AuthService again.")
        #expect(calls.count == asked, "the children were already drawn, so nothing was asked again")
        #expect(Set(c.document.objects.values.filter { $0.parentID == "auth" }.map(\.id)) == ids,
                "the same ids came back, not a second set")
        #expect(c.document.objects.values.allSatisfy { !$0.hidden })
    }

    /// TC5. Zooming back out preserves the parent diagram: the container the
    /// person is looking at is the same box, in the same place, with the same
    /// label, before the collapse and after the re-expand.
    @Test("the parent diagram is unchanged across a collapse and a re-expand")
    @MainActor
    func collapseKeepsTheParentDiagram() async {
        let (c, drawer, _) = await Self.expanded()
        let before = c.document["auth"]!
        let childFrames = Dictionary(uniqueKeysWithValues: c.document.objects.values
            .filter { $0.parentID == "auth" }.map { ($0.id, $0.frame) })

        _ = await drawer.draw([DrawOperation(op: "collapse", id: "auth")])
        #expect(c.document["auth/signIn"]?.hidden == true, "the subtree really did go away in between")
        #expect(c.document["auth"]?.frame == before.frame, "collapsing does not move or resize the parent")
        _ = await drawer.draw([DrawOperation(op: "expand", id: "auth")])

        #expect(c.document["auth"]?.frame == before.frame)
        #expect(c.document["auth"]?.label == before.label)
        for (id, frame) in childFrames {
            #expect(c.document[id]?.frame == frame, "\(id) came back where it was")
        }
    }

    @Test("collapsing a node with nothing inside it, and collapsing one twice, each say so and write nothing")
    @MainActor
    func collapseWithNothingToHideSaysSo() async {
        let (c, drawer, counter) = await Self.expanded()
        let empty = await drawer.draw([DrawOperation(op: "create_node", id: "store", label: "Store")])
        #expect(empty.wrote)

        let nothingInside = await drawer.draw([DrawOperation(op: "collapse", id: "store")])
        #expect(!nothingInside.wrote)
        #expect(nothingInside.sentence == "Store has nothing inside it to hide.")

        _ = await drawer.draw([DrawOperation(op: "collapse", id: "auth")])
        let baseline = counter.count
        let again = await drawer.draw([DrawOperation(op: "collapse", id: "auth")])
        #expect(!again.wrote)
        #expect(again.sentence == "AuthService is already collapsed.")
        #expect(counter.count == baseline, "a second collapse writes nothing")
        _ = c
    }

    /// A collapse draws nothing, so the counted half of the sentence — the
    /// one that says how many nodes and connections landed — has nothing to
    /// report. When the ops travelling beside it were already satisfied it
    /// must not report that as "Drew .".
    @Test("a collapse beside an op that changed nothing says only what the collapse did")
    @MainActor
    func collapseBesideANoOpSaysOnlyTheCollapse() async {
        let (c, drawer, _) = await Self.expanded()
        _ = await drawer.draw([
            DrawOperation(op: "create_node", id: "store", label: "Store"),
            DrawOperation(op: "connect", from: "auth", to: "store"),
        ])

        let outcome = await drawer.draw([
            DrawOperation(op: "collapse", id: "auth"),
            DrawOperation(op: "connect", from: "auth", to: "store"),
        ])
        #expect(outcome.wrote)
        #expect(outcome.sentence == "Collapsed the details inside AuthService.")
        _ = c
    }

    @Test("collapsing an id that is not on the canvas writes nothing and says which id")
    @MainActor
    func collapseUnknownIDWritesNothing() async {
        let (c, drawer, _) = await Self.expanded()
        let outcome = await drawer.draw([DrawOperation(op: "collapse", id: "ghost")])
        _ = c
        #expect(!outcome.wrote)
        #expect(outcome.sentence == "I can't collapse ghost: there is no node with that id on the canvas.")
    }

    /// The page scrolls what a batch focuses into view. After either op that
    /// is the node the person named — the children it shows or hides are
    /// inside it, and focusing them instead would scroll past the container
    /// the person is reading.
    @Test("expand and collapse both focus the node itself, not the parts inside it")
    @MainActor
    func bothOpsFocusTheNodeItself() async {
        let log = PushLog()
        let registry = CanvasCoordinatorRegistry()
        let (id, c, _) = Self.board(registry, sendToPage: { log.append($0, $1) })
        let drawer = CanvasDrawer(registry: registry, boardID: id, graph: ScriptedGraph(
            resolution: .success(Self.resolved("AuthService")),
            neighbourhood: .success([Self.neighbour("signIn", "member"), Self.neighbour("signOut", "member")])
        ))
        _ = await drawer.draw([DrawOperation(op: "create_node", id: "auth", label: "AuthService")])
        // Only a ready page is delivered to; before that the host queues.
        c.islandHost.handle(inbound: .unknown(type: "ready", raw: Data()))

        // Wave 2 (whiteboard highlight): the node is lit with `show`, which
        // scrolls to it; the scene push itself scrolls nowhere.
        _ = await drawer.draw([DrawOperation(op: "expand", id: "auth")])
        #expect(log.lastShown == [.show(blockID: "auth", emphasis: .highlight)],
                "the expanded node, not its new children")

        _ = await drawer.draw([DrawOperation(op: "collapse", id: "auth")])
        #expect(log.lastShown == [.show(blockID: "auth", emphasis: .highlight)])
    }
}

/// VOI-230: a list of id operations is applied as one patch, so a Walk step
/// is one visible change.
extension CanvasDrawerTests {
    @Test("a batch of move, restyle and relabel ops is one scene push and keeps every id")
    @MainActor
    func idBatchIsOneScenePush() async {
        let log = PushLog()
        let registry = CanvasCoordinatorRegistry()
        let (id, c, _) = Self.board(registry, sendToPage: { log.append($0, $1) })
        let drawer = CanvasDrawer(registry: registry, boardID: id)
        _ = await drawer.draw([
            DrawOperation(op: DrawOperation.createNode, id: "a", label: "A"),
            DrawOperation(op: DrawOperation.createNode, id: "b", label: "B"),
            DrawOperation(op: DrawOperation.createNode, id: "queue", label: "Queue", kind: "container"),
            DrawOperation(op: DrawOperation.connect, from: "a", to: "b"),
        ])
        c.islandHost.handle(inbound: .unknown(type: "ready", raw: Data()))
        let idsBefore = Set(c.document.objects.keys)
        let pushesBefore = log.collected.filter { if case .updateScene = $0.message { true } else { false } }.count

        let outcome = await drawer.draw([
            DrawOperation(op: DrawOperation.move, id: "b", into: "queue"),
            DrawOperation(op: DrawOperation.restyle, id: "a", style: "visited"),
            DrawOperation(op: DrawOperation.restyle, id: "b", style: "queued"),
            DrawOperation(op: DrawOperation.update, id: "queue", label: "Queue: B"),
        ])
        #expect(outcome.wrote)
        let pushes = log.collected.filter { if case .updateScene = $0.message { true } else { false } }.count
        #expect(pushes - pushesBefore == 1)
        #expect(Set(c.document.objects.keys) == idsBefore)
        #expect(c.document["queue"]!.frame.contains(c.document["b"]!.frame))
        #expect(c.document["b"]?.style.stroke == WalkStyle.queued.stroke)
        #expect(c.document["queue"]?.label == "Queue: B")
    }
}
