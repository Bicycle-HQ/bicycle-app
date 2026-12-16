import CoreGraphics
import Foundation
import Testing
@testable import Base
@testable import Compose
@testable import Stage
@testable import Work

// Wave 6 (VOI-232), Task 5: the board ports. `IslandSurface` is what the
// writers (working islands, the author, follow-ups) put islands on a board
// through; `BoardEvents` replaces the three static canvas hooks with
// per-board observers; `RunsReading` replaces `BoardContextProvider.readWork`.

// MARK: - A fake surface

/// Records every call a writer makes and keeps the documents it was handed,
/// so a test can see what reached the board without a coordinator.
@MainActor
private final class FakeSurface: IslandSurface {
    enum Call: Equatable {
        case parentAsked(clicked: String?)
        case mint(id: String, type: String, parent: String?, cause: String)
        case edge(from: String, to: String)
        case update(island: String, journal: Bool)
        case minimize(island: String, Bool)
    }

    private(set) var calls: [Call] = []
    private var objects: [String: CanvasObject] = [:]

    var document: CanvasDocument { CanvasDocument(objects: objects) }
    var islandInViewID: String? { nil }
    var selectedAnchor: IslandDocument.Anchor? { nil }

    func mintIsland(id: String, type: String, title: String, document: IslandDocument?,
                    parentIslandID: String?, size: BoardSize?, cause: String) -> ApplyResult {
        calls.append(.mint(id: id, type: type, parent: parentIslandID, cause: cause))
        objects[id] = CanvasObject(
            id: id, kind: .island, frame: .zero, label: title, author: .model,
            island: CanvasObject.IslandPayload(minimized: false, islandType: type, document: document))
        return .applied(newRevision: 1)
    }

    func updateDocument(islandID: String, journal: Bool, title: String?,
                        _ mutate: (inout IslandDocument) -> Void) -> ApplyResult {
        calls.append(.update(island: islandID, journal: journal))
        guard var object = objects[islandID], var doc = object.island?.document else {
            return .applied(newRevision: -1)
        }
        mutate(&doc)
        if journal { doc.revision += 1 }
        object.island?.document = doc
        objects[islandID] = object
        return .applied(newRevision: doc.revision)
    }

    func removeIsland(islandID: String) -> ApplyResult { .applied(newRevision: -1) }

    func setMinimized(islandID: String, _ minimized: Bool) -> ApplyResult {
        calls.append(.minimize(island: islandID, minimized))
        return .applied(newRevision: 1)
    }

    func addConversationEdge(from: String, to: String, label: String) -> ApplyResult {
        calls.append(.edge(from: from, to: to))
        return .applied(newRevision: 1)
    }

    func show(_ address: Address, takeCamera: Bool) {}

    func parentForNewWorkingIsland(clickedIslandID: String?)
        -> (parent: String?, rule: IslandParentRule) {
        calls.append(.parentAsked(clicked: clickedIslandID))
        return (nil, .none)
    }

    func clearSelection(in islandID: String) {}
    func applyModelWriteBatch(_ writes: [CanvasWrite], focus: [String]?) -> BatchResult { .applied([]) }
    func voiceTurnWrote(_ islandID: String) {}
    func islandAmended(_ islandID: String, changed: [String]) {}
    func tearDownIslandHosts() -> Int { 0 }
}

/// One board, one fake surface.
@MainActor
private final class FakeSurfaces: BoardSurfaces {
    let board: UUID
    let surface = FakeSurface()
    init(board: UUID) { self.board = board }
    func surface(for boardID: UUID) -> (any IslandSurface)? { boardID == board ? surface : nil }
    func unregister(_ boardID: UUID) {}
}

// MARK: - A recording observer

@MainActor
private final class Recorder: BoardEventObserver {
    let name: String
    let log: EventLog
    init(_ name: String, log: EventLog) { self.name = name; self.log = log }
    func boardEvent(_ event: BoardEvent, board: UUID) { log.entries.append((name, event, board)) }
}

@MainActor
private final class EventLog {
    var entries: [(observer: String, event: BoardEvent, board: UUID)] = []
    func events(of observer: String) -> [BoardEvent] { entries.filter { $0.observer == observer }.map(\.event) }
}

private final class NeverFiresClock: DeltaCoalescerClock, @unchecked Sendable {
    func now() async -> TimeInterval { 0 }
    func scheduleFlush(deadline: TimeInterval, action: @escaping @Sendable () async -> Void) async {}
}

@MainActor
private func coordinator(_ boardID: UUID) -> BoardCanvasCoordinator {
    BoardCanvasCoordinator(boardID: boardID, sessionID: "sess-\(boardID.uuidString.prefix(4))", events: [],
                           appendEvent: { _ in }, narrationSink: { _ in }, sendToPage: { _, _ in },
                           clock: NeverFiresClock())
}

@Suite("Board ports (VOI-232)")
@MainActor
struct IslandSurfaceTests {

    // MARK: IslandSurface

    @Test("the working island driver mints and updates through the IslandSurface it is given")
    func workingIslandDriverWritesThroughTheSurface() throws {
        let boardID = UUID()
        let surfaces = FakeSurfaces(board: boardID)
        let driver = WorkingIslandDriver(registry: surfaces)
        let run = WorkRun(id: UUID(), brief: "how does the lookup lane fork?", cwd: "/repo", parentSessionID: nil,
                          verb: .claude, scope: .board(id: boardID, sessionID: "sess-1"), startedAt: Date(),
                          state: .running, finishedAt: nil)
        let id = WorkingIslandDriver.islandID(for: run)

        driver.runStarted(run)
        driver.runFinished(run, spoken: "it forks at the router", failure: nil)

        #expect(surfaces.surface.calls == [
            .parentAsked(clicked: nil),
            .mint(id: id, type: "openui", parent: nil, cause: "working_island_\(run.lane.rawValue)"),
            .update(island: id, journal: true),
            .minimize(island: id, true),
        ])
        let document = try #require(surfaces.surface.document[id]?.island?.document)
        #expect(document.status == .complete)
        #expect(document.spoken == "it forks at the router")
        #expect(document.revision == 1, "one journaled write bumps the revision once")
    }

    // MARK: BoardEvents

    @Test("a cue shown on board B reaches B's observer, not A's; a reset on A reaches only A's")
    func boardEventsArePerBoard() {
        let (a, b) = (UUID(), UUID())
        let registry = CanvasCoordinatorRegistry()
        let (coordinatorA, coordinatorB) = (coordinator(a), coordinator(b))
        registry.register(coordinatorA, for: a)
        registry.register(coordinatorB, for: b)
        for (c, island) in [(coordinatorA, "island-a"), (coordinatorB, "island-b")] {
            c.mintIsland(id: island, type: "openui", title: island,
                         document: IslandDocument(text: "root = Card([])", source: .authored(jobID: UUID(), model: "m")),
                         parentIslandID: nil)
        }
        let log = EventLog()
        let (observerA, observerB) = (Recorder("A", log: log), Recorder("B", log: log))
        registry.addObserver(observerA, board: a)
        registry.addObserver(observerB, board: b)

        #expect(coordinatorB.showCue(Address(surface: "island-b")))
        #expect(log.events(of: "B") == [.islandCueShown(Address(surface: "island-b"))])
        #expect(log.events(of: "A").isEmpty, "board B's cue reached board A's observer")
        #expect(log.entries.map(\.board) == [b])

        coordinatorA.resetCues(.bargeIn)
        #expect(log.events(of: "A") == [.cuesReset(.bargeIn)])
        #expect(log.events(of: "B") == [.islandCueShown(Address(surface: "island-b"))])
    }

    @Test("observers are told synchronously, in the order they were added, once each, and held weakly")
    func observersAreOrderedOnceAndWeak() {
        let board = UUID()
        let registry = CanvasCoordinatorRegistry()
        let c = coordinator(board)
        registry.register(c, for: board)
        let log = EventLog()
        let first = Recorder("first", log: log)
        let second = Recorder("second", log: log)
        registry.addObserver(first, board: board)
        registry.addObserver(second, board: board)
        registry.addObserver(first, board: board)  // again: still told once
        do {
            let gone = Recorder("gone", log: log)
            registry.addObserver(gone, board: board)
        }

        c.resetCues(.replyOpened)

        #expect(log.entries.map(\.observer) == ["first", "second"],
                "the call returned before every observer was told, or told one twice, or a freed one")
    }

    // MARK: RunsReading

    @Test("RunsReading returns the same runs and pending dispatches today's readWork closure read")
    func runsReadingMatchesReadWork() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("runs-reading-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let store = BoardStore(directory: dir)
        let board = Board.headless(name: "runsboard", cwd: "/repo", agent: .claude)
        try store.save(board)
        let ledger = OneOpenDispatch(PendingDispatch(brief: "a long job", token: "tok-open",
                                                     dispatchedAt: Date().addingTimeInterval(-60),
                                                     transcriptOffset: 0, boardID: board.id),
                                     session: board.sessionID)
        // A runner that holds its run open until it is cancelled.
        let lookups = LookupCoordinator(runner: { _, _, token, _, _, _ in
            while !token.isCancelled { usleep(5_000) }
            return .failure(.launchFailed("cancelled"))
        })
        let manager = SessionManager(boardStore: store, dispatchLedger: ledger, lookups: lookups)
        manager.hookStatusProbe = { .installed }
        manager.run(BoardJob(boardID: board.id, words: ["add a rate limiter"]))

        // Today's closure, AppModel.swift:839, verbatim.
        let readWork: @MainActor (UUID) -> (lookups: [WorkRun], dispatches: [PendingDispatch]) = { boardID in
            guard let board = manager.boards.first(where: { $0.id == boardID }) else { return ([], []) }
            return (manager.lookups.runs(inScopeOf: board.sessionID),
                    manager.pendingDispatches(for: board.sessionID))
        }
        let today = readWork(board.id)
        let runs: any RunsReading = manager
        let snapshot = await runs.snapshot(board: board.id)

        #expect(today.lookups.count == 1 && today.dispatches.count == 1, "the fixture is one running, one pending")
        #expect(today.lookups.first?.state == .running)
        #expect(snapshot.lookups == today.lookups)
        #expect(snapshot.dispatches == today.dispatches)
        let unknown = await runs.snapshot(board: UUID())
        #expect(unknown.lookups.isEmpty && unknown.dispatches.isEmpty)

        for run in manager.lookups.runs { manager.lookups.cancel(run.id) }
    }
}

/// A dispatch ledger that hands back one open dispatch at construction.
private final class OneOpenDispatch: DispatchLedger, @unchecked Sendable {
    private let open: [String: [PendingDispatch]]
    init(_ dispatch: PendingDispatch, session: String) { open = [session: [dispatch]] }
    func recordSent(_ scope: ConversationScope, dispatch: PendingDispatch) throws {}
    func recordCorrelated(_ scope: ConversationScope, token: String, cardID: UUID,
                          promptID: String, window: TurnWindow) throws {}
    func recordAbandoned(_ scope: ConversationScope, token: String, reason: String) throws {}
    func openDispatches() throws -> [String: [PendingDispatch]] { open }
}
