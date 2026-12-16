import Foundation
import Testing
@testable import Base
@testable import KnowledgeBase
@testable import Whiteboard
@testable import Stage

// VOI-87 S6 — `BoardCanvasCoordinator`, the one object that owns a board
// canvas's loop: journal in (replay), island changes lifted and journaled
// through, document rendered back out to the island.
//
// Everything here drives the coordinator through its injected seams — the
// journal append closure, the narration sink, and the page transport behind
// its `IslandHostModel` — never through a WKWebView or SQLite. The fake host
// is capture-and-inject: outbound messages land in `OutboundLog`, inbound
// ones are fed through `coordinator.islandHost.handle(inbound:)`, which is
// exactly the production path (`IslandWebHost` decodes and calls the same
// method).

// MARK: - Recorders

/// Collects every journal event the coordinator appends. Locked because the
/// contract does not promise which context the append closure runs on.
private final class JournalLog: @unchecked Sendable {
    private let lock = NSLock()
    private var rows: [JournalEvent] = []

    func append(_ event: JournalEvent) {
        lock.lock(); defer { lock.unlock() }
        rows.append(event)
    }

    var events: [JournalEvent] {
        lock.lock(); defer { lock.unlock() }
        return rows
    }

    /// Drops everything recorded so far — used after open, so a test about
    /// a later change is not asserting through the default island's create.
    func reset() {
        lock.lock(); defer { lock.unlock() }
        rows.removeAll()
    }
}

/// Collects every outbound message the coordinator's host model delivers to
/// the (fake) page transport.
private final class OutboundLog: @unchecked Sendable {
    private let lock = NSLock()
    private var rows: [IslandOutbound] = []

    func append(_ message: IslandOutbound) {
        lock.lock(); defer { lock.unlock() }
        rows.append(message)
    }

    var messages: [IslandOutbound] {
        lock.lock(); defer { lock.unlock() }
        return rows
    }

    func reset() {
        lock.lock(); defer { lock.unlock() }
        rows.removeAll()
    }

    /// Just the `updateScene` payloads, in delivery order.
    var updateScenes: [String] {
        messages.compactMap {
            if case let .updateScene(elementsJSON, _) = $0 { return elementsJSON }
            return nil
        }
    }

    /// Just the `updateScene` viewports, in delivery order (VOI-43).
    var updateSceneAppStates: [IslandScene.AppState?] {
        messages.compactMap {
            if case let .updateScene(_, appState) = $0 { return .some(appState) }
            return nil
        }
    }
}

/// Collects every narrated sentence. Locked because the coalescer's sink
/// runs inside the actor, not on the main actor.
private final class NarrationLog: @unchecked Sendable {
    private let lock = NSLock()
    private var rows: [String] = []

    func append(_ sentence: String) {
        lock.lock(); defer { lock.unlock() }
        rows.append(sentence)
    }

    var sentences: [String] {
        lock.lock(); defer { lock.unlock() }
        return rows
    }
}

/// A clock that never fires on its own — narration flushes only when a test
/// says so, which is what makes every narration assertion deterministic
/// (VOI-30: no sleep, no wall clock, no load-dependent flake).
private final class NeverFiresClock: DeltaCoalescerClock, @unchecked Sendable {
    func now() async -> TimeInterval { 0 }
    func scheduleFlush(deadline: TimeInterval, action: @escaping @Sendable () async -> Void) async {}
}

// MARK: - Harness

@MainActor
private final class Harness {
    let boardID: UUID
    let sessionID = "sess-1"
    let journal: JournalLog
    let outbound: OutboundLog
    let narrations: NarrationLog
    let coordinator: BoardCanvasCoordinator

    init(events: [JournalEvent]) {
        let boardID = UUID()
        let journal = JournalLog()
        let outbound = OutboundLog()
        let narrations = NarrationLog()
        self.boardID = boardID
        self.journal = journal
        self.outbound = outbound
        self.narrations = narrations
        coordinator = BoardCanvasCoordinator(
            boardID: boardID,
            sessionID: "sess-1",
            events: events,
            appendEvent: { journal.append($0) },
            narrationSink: { narrations.append($0) },
            sendToPage: { _, message in outbound.append(message) },
            clock: NeverFiresClock()
        )
    }
}

// MARK: - Fixtures

private func createdEvent(_ object: CanvasObject, sessionID: String = "sess-1", boardID: UUID? = nil) throws -> JournalEvent {
    let json = String(data: try JSONEncoder().encode(object), encoding: .utf8)!
    return JournalEvent(
        sessionID: sessionID,
        boardID: boardID,
        kind: .canvasObjectCreated(CanvasEventPayload(
            objectID: object.id, objectJSON: json,
            revision: object.revision, author: object.author.rawValue
        ))
    )
}

/// The test's stand-in for the page echoing back exactly what render
/// pushed: one `RenderedElement`, restated as the `IslandElement` the wire
/// would deliver — same id, same geometry, same `customData` stamp, same
/// bindings and `containerId`.
private func echoed(_ rendered: ElementMapping.RenderedElement) -> IslandElement {
    IslandElement(
        id: rendered.id, type: rendered.type,
        x: rendered.x, y: rendered.y,
        width: rendered.width, height: rendered.height,
        text: rendered.text,
        customData: [
            "id": rendered.customData.id,
            "kind": rendered.customData.kind,
            "author": rendered.customData.author,
        ],
        startBindingElementID: rendered.startBinding?.elementId,
        endBindingElementID: rendered.endBinding?.elementId,
        containerId: rendered.containerId
    )
}

private func isCanvasCreated(_ event: JournalEvent) -> CanvasEventPayload? {
    if case let .canvasObjectCreated(payload) = event.kind { return payload }
    return nil
}

private func isCanvasUpdated(_ event: JournalEvent) -> CanvasEventPayload? {
    if case let .canvasObjectUpdated(payload) = event.kind { return payload }
    return nil
}

private func isCanvasDeleted(_ event: JournalEvent) -> CanvasEventPayload? {
    if case let .canvasObjectDeleted(payload) = event.kind { return payload }
    return nil
}

/// Every canvas event whose object is NOT an island — i.e. the semantic
/// writes. VOI-43 added a second, parallel stream of island-object updates
/// (the stored scene), and the tests that were written to say "the echo
/// guard journaled nothing" mean nothing *semantic*.
private func nonIslandEvents(_ events: [JournalEvent]) -> [JournalEvent] {
    events.filter { event in
        guard let payload = isCanvasCreated(event) ?? isCanvasUpdated(event) ?? isCanvasDeleted(event)
        else { return false }
        return !payload.objectID.hasPrefix("island-") && payload.objectID != "isl-1"
    }
}

/// The object ids of the island updates that carry a stored scene (VOI-43).
private func sceneEventIDs(_ events: [JournalEvent]) -> [String] {
    events.compactMap { event -> String? in
        guard let payload = isCanvasUpdated(event),
              let data = payload.objectJSON.data(using: .utf8),
              let object = try? JSONDecoder().decode(CanvasObject.self, from: data),
              object.island?.scene != nil
        else { return nil }
        return payload.objectID
    }
}

/// The stored scene on a board's sketch island, if it has one.
@MainActor
private func storedScene(_ coordinator: BoardCanvasCoordinator) -> IslandScene? {
    coordinator.document.objects.values
        .first { $0.island?.islandType == "excalidraw" }?
        .island?.scene
}

// MARK: - Tests

@Suite("BoardCanvasCoordinator")
struct BoardCanvasCoordinatorTests {

    // MARK: Hosts

    @Test @MainActor
    func hostsPerIsland() {
        let h = Harness(events: [])
        let coordinator = h.coordinator
        let sketch = coordinator.islandHost
        #expect(sketch === coordinator.host(for: coordinator.sketchIslandID))
        let other = coordinator.host(for: "working-abc")
        #expect(other !== sketch)
    }

    // MARK: Open

    @Test @MainActor
    func openWithEmptyJournalMintsEveryDefaultCatalogIsland() throws {
        let h = Harness(events: [])

        // Sketch and activity — the owner's default two. Debug is minted on
        // demand only (`setDebugIslandVisible`); talk is retired (the mic
        // button on the canvas replaces it), so neither is minted here.
        let types = h.coordinator.canvas.islands.compactMap { $0.island?.islandType }.sorted()
        #expect(types == ["activity", "excalidraw"])

        let sketch = try #require(h.coordinator.canvas.islands.first { $0.island?.islandType == "excalidraw" })
        #expect(sketch.kind == .island)
        #expect(sketch.author == .model)
        #expect(sketch.frame == BoardRect(x: 40, y: 40, width: 720, height: 480))
        #expect(sketch.island?.minimized == false)

        // No talk island exists on a fresh board at all.
        #expect(h.coordinator.canvas.islands.first { $0.island?.islandType == "talk" } == nil)

        // Every mint is journaled, model-authored, on this board.
        let creates = h.journal.events.compactMap(isCanvasCreated)
        #expect(creates.count == 2)
        #expect(creates.allSatisfy { $0.author == "model" })
        #expect(Set(creates.map(\.objectID)) == Set(h.coordinator.canvas.islands.map(\.id)))
        #expect(h.journal.events.allSatisfy { $0.boardID == h.boardID && $0.sessionID == h.sessionID })
    }

    /// Idempotence, proven against the coordinator's OWN output rather than a
    /// hand-written fixture: whatever open journaled the first time is
    /// replayed into a second coordinator, which must mint nothing.
    @Test @MainActor
    func reopeningABoardMintsNothingASecondTime() {
        let first = Harness(events: [])
        let minted = first.journal.events
        // Sketch and activity only — talk is retired and no longer minted.
        #expect(minted.count == 2)

        let second = Harness(events: minted)

        #expect(second.coordinator.canvas.islands.map(\.id) == first.coordinator.canvas.islands.map(\.id))
        #expect(second.coordinator.canvas.islands.map(\.frame) == first.coordinator.canvas.islands.map(\.frame))
        // A replay is a read: nothing lands back in the journal.
        #expect(second.journal.events.isEmpty)
    }

    /// A board saved before shapes were sized to their labels is refit on
    /// open (`BoardRefit`), journaled as model updates like the mints above,
    /// and a second open of the result writes nothing.
    @Test @MainActor
    func openRefitsASavedBoardOnceAndJournalsIt() throws {
        var diamond = CanvasObject(id: "q", kind: .node, frame: BoardRect(x: 80, y: 260, width: 180, height: 75),
                                   label: "Question: How do you sort a hand of cards?", author: .model)
        diamond.style.shape = DrawPlanner.decisionShape
        // The person's own shape: refit moves it, and that is not an edit
        // by anyone, so it stays theirs and nobody "last edited" it.
        let below = CanvasObject(id: "b", kind: .node, frame: BoardRect(x: 80, y: 420, width: 180, height: 64),
                                 label: "Below", author: .user)
        let first = Harness(events: [try createdEvent(diamond), try createdEvent(below)])
        let updates = first.journal.events.compactMap(isCanvasUpdated)
        #expect(Set(updates.map(\.objectID)) == ["q", "b"])
        #expect(updates.allSatisfy { $0.author == CanvasWrite.refitJournalAuthor }, "\(updates.map(\.author))")
        #expect(first.coordinator.document["b"]?.author == .user)
        let provenance = BoardContextBuilder.provenance(
            fromJournal: [try createdEvent(diamond), try createdEvent(below)] + first.journal.events)
        #expect(provenance["b"]?.lastEditedBy == .user, "a refit move was read as an edit")
        #expect(provenance["q"]?.updated == provenance["q"]?.created)
        let grown = try #require(first.coordinator.document["q"]).frame
        #expect(grown.size == LayoutMetrics.fittedSize(for: diamond))
        #expect(try #require(first.coordinator.document["b"]).frame.minY > below.frame.minY)

        let second = Harness(events: [try createdEvent(diamond), try createdEvent(below)] + first.journal.events)
        #expect(second.journal.events.isEmpty, "\(second.journal.events.map(\.kind))")
        #expect(second.coordinator.document["q"]?.frame == grown)
    }

    @Test @MainActor
    func replayOnOpenRestoresObjectsAndMintsOnlyTheIslandsTheBoardLacks() throws {
        let node = CanvasObject(
            id: "n1", kind: .node,
            frame: BoardRect(x: 10, y: 20, width: 100, height: 60),
            label: "Login", revision: 3, author: .model
        )
        // A board from before native islands existed: one sketch island,
        // under an id this build would never mint.
        let island = CanvasObject(
            id: "isl-1", kind: .island,
            frame: BoardRect(x: 200, y: 200, width: 400, height: 300),
            revision: 1, author: .model,
            island: CanvasObject.IslandPayload(minimized: false)
        )
        let h = Harness(events: [try createdEvent(node), try createdEvent(island)])

        #expect(h.coordinator.document["n1"]?.label == "Login")
        #expect(h.coordinator.document["n1"]?.revision == 3)

        // The existing sketch is kept AS IT IS — not duplicated under the
        // catalog's own id, and not moved to the catalog's default frame.
        let sketches = h.coordinator.canvas.islands.filter { $0.island?.islandType == "excalidraw" }
        #expect(sketches.map(\.id) == ["isl-1"])
        #expect(sketches.first?.frame == BoardRect(x: 200, y: 200, width: 400, height: 300))

        // The one it genuinely lacks (activity) is minted; talk is retired
        // and never minted at all.
        let types = h.coordinator.canvas.islands.compactMap { $0.island?.islandType }.sorted()
        #expect(types == ["activity", "excalidraw"])
        #expect(h.journal.events.compactMap(isCanvasCreated).count == 1)
    }

    /// An island type this build has never heard of survives replay intact —
    /// it is neither dropped nor treated as a missing catalog default.
    @Test @MainActor
    func anUnknownIslandTypeSurvivesReplayAndIsNotReMinted() throws {
        let wormhole = CanvasObject(
            id: "isl-wormhole", kind: .island,
            frame: BoardRect(x: 900, y: 900, width: 200, height: 200),
            revision: 0, author: .model,
            island: CanvasObject.IslandPayload(minimized: false, islandType: "wormhole")
        )
        let h = Harness(events: [try createdEvent(wormhole)])

        #expect(h.coordinator.document["isl-wormhole"]?.island?.islandType == "wormhole")
        // Talk is retired and never minted; the unknown type still survives.
        let types = h.coordinator.canvas.islands.compactMap { $0.island?.islandType }.sorted()
        #expect(types == ["activity", "excalidraw", "wormhole"])
    }

    // MARK: Debug island — minted on demand, minimized on the way out

    @Test @MainActor
    func debugIslandIsMintedOnFirstShowAndMinimizedRatherThanDeletedOnHide() throws {
        let h = Harness(events: [])
        h.journal.reset()

        func debugIsland() -> CanvasObject? {
            h.coordinator.canvas.islands.first { $0.island?.islandType == "debug" }
        }

        // Not there until asked for.
        #expect(debugIsland() == nil)

        h.coordinator.setDebugIslandVisible(true)
        let minted = try #require(debugIsland())
        #expect(minted.island?.minimized == false)
        #expect(minted.frame == BoardRect(x: 780, y: 372, width: 360, height: 160))
        #expect(h.journal.events.compactMap(isCanvasCreated).map(\.objectID) == [minted.id])
        #expect(!minted.frame.intersects(BoardRect(x: 40, y: 40, width: 720, height: 480)))

        // Asking again while it is already showing writes nothing.
        h.journal.reset()
        h.coordinator.setDebugIslandVisible(true)
        #expect(h.journal.events.isEmpty)

        // Off minimizes — the island survives, journaled as an update.
        h.coordinator.setDebugIslandVisible(false)
        #expect(debugIsland()?.island?.minimized == true)
        let updates = h.journal.events.compactMap(isCanvasUpdated)
        #expect(updates.map(\.objectID) == [minted.id])
        #expect(h.journal.events.compactMap(isCanvasDeleted).isEmpty)

        // Off again is a no-op, not a second write.
        h.journal.reset()
        h.coordinator.setDebugIslandVisible(false)
        #expect(h.journal.events.isEmpty)

        // On again restores the SAME island rather than minting a second.
        h.coordinator.setDebugIslandVisible(true)
        #expect(debugIsland()?.id == minted.id)
        #expect(debugIsland()?.island?.minimized == false)
        #expect(h.coordinator.canvas.islands.filter { $0.island?.islandType == "debug" }.count == 1)
        #expect(h.journal.events.compactMap(isCanvasCreated).isEmpty)
    }

    // MARK: Change batches

    @Test @MainActor
    func userChangeBatchLiftsAppliesJournalsAndNarratesOnce() async {
        let h = Harness(events: [])
        h.journal.reset()

        let rect = IslandElement(id: "e1", type: "rectangle", x: 5, y: 6, width: 50, height: 40)
        await h.coordinator.handleIslandChange(elements: [rect], appStateVersion: 1)

        let minted = h.coordinator.document["user-e1"]
        #expect(minted?.kind == .node)
        #expect(minted?.author == .user)
        #expect(minted?.frame == BoardRect(x: 5, y: 6, width: 50, height: 40))
        #expect(h.journal.events.compactMap(isCanvasCreated).map(\.objectID) == ["user-e1"])

        await h.coordinator.flushNarration(reason: .turnBoundary)
        #expect(h.narrations.sentences == ["user changed the drawing"])

        // A second flush with nothing new pending says nothing more.
        await h.coordinator.flushNarration(reason: .turnBoundary)
        #expect(h.narrations.sentences.count == 1)
    }

    @Test @MainActor
    func echoBatchNeitherJournalsNorNarratesNorBumpsRevisions() async throws {
        let node = CanvasObject(
            id: "n1", kind: .node,
            frame: BoardRect(x: 10, y: 20, width: 100, height: 60),
            label: "Login", revision: 2, author: .model
        )
        let island = CanvasObject(
            id: "isl-1", kind: .island,
            frame: BoardRect(x: 200, y: 200, width: 400, height: 300),
            revision: 0, author: .model,
            island: CanvasObject.IslandPayload(minimized: false)
        )
        let h = Harness(events: [try createdEvent(node), try createdEvent(island)])
        // Open mints the native islands this board lacks — that is N1's own
        // behaviour, covered by its own tests. This test is about what the
        // ECHO does, so the journal starts from after open.
        h.journal.reset()

        // The page round-trips exactly what render pushed: the node's
        // rectangle plus its bound label, stamps intact, nothing edited.
        let scene = ElementMapping.render([try #require(h.coordinator.document["n1"])])
        await h.coordinator.handleIslandChange(elements: scene.map(echoed), appStateVersion: 7)

        // VOI-43 changed what "nothing happened" means here. The echo still
        // journals no SEMANTIC write — that is what the echo guard is for —
        // but the batch does now store the page's scene on the sketch
        // island, because the owner's requirement is that every change
        // stores the board's state whether or not the lift recognised it.
        #expect(nonIslandEvents(h.journal.events).isEmpty)
        #expect(h.coordinator.document["n1"]?.revision == 2)
        await h.coordinator.flushNarration(reason: .turnBoundary)
        #expect(h.narrations.sentences.isEmpty)
    }

    /// The v57 whiteboard echo: the model draws two nodes and an edge, the
    /// page sends the scene back with the arrow's laid-out frame (the stored
    /// edge frame is `.zero`) and the node labels word-wrapped with "\n".
    /// Nothing a person did changed anything, so nothing flips to `.user`,
    /// nothing is journaled again, and nothing is narrated.
    @Test("an echo of a model draw keeps nodes and edges model-authored and journals nothing")
    @MainActor
    func echoOfModelDrawWithEdgeAndWrappedLabelsIsRecognized() async throws {
        let h = Harness(events: [])
        h.coordinator.islandHost.handle(inbound: .unknown(type: "ready", raw: Data()))
        let a = CanvasObject(id: "auth", kind: .node, frame: BoardRect(x: 0, y: 0, width: 180, height: 64),
                             label: "Validate the incoming payment request", author: .model)
        let b = CanvasObject(id: "store", kind: .node, frame: BoardRect(x: 0, y: 200, width: 180, height: 64),
                             label: "Store the ledger entry", author: .model)
        let e = CanvasObject(id: "edge:auth->store", kind: .edge, frame: .zero, author: .model,
                             edge: .init(from: "auth", to: "store"))
        _ = h.coordinator.applyModelWriteBatch([
            CanvasWrite(op: .create(a), baseRevision: nil, author: .model),
            CanvasWrite(op: .create(b), baseRevision: nil, author: .model),
            CanvasWrite(op: .create(e), baseRevision: nil, author: .model),
        ])
        await h.coordinator.flushNarration(reason: .turnBoundary)
        h.journal.reset()
        let before = h.narrations.sentences.count

        let ids = ["auth", "store", "edge:auth->store"]
        let scene = ElementMapping.render(try ids.map { try #require(h.coordinator.document[$0]) })
        // The fixture is only meaningful if it carries both echo shapes.
        #expect(scene.contains { $0.type == "text" && ($0.text ?? "").contains("\n") })
        #expect(scene.contains { $0.type == "arrow" && ($0.width > 0 || $0.height > 0) })

        await h.coordinator.handleIslandChange(elements: scene.map(echoed), appStateVersion: 3)

        for id in ids {
            #expect(h.coordinator.document[id]?.author == .model, "\(id) flipped author")
        }
        #expect(nonIslandEvents(h.journal.events).isEmpty)
        await h.coordinator.flushNarration(reason: .turnBoundary)
        #expect(h.narrations.sentences.count == before)

        // A real move after the echo is still the person's edit.
        h.journal.reset()
        let rect = try #require(scene.first { $0.id == "store" && $0.type == "rectangle" })
        var moved = echoed(rect)
        moved.x = 400
        await h.coordinator.handleIslandChange(elements: [moved], appStateVersion: 4)
        #expect(h.coordinator.document["store"]?.author == .user)
        #expect(h.coordinator.document["store"]?.frame.origin.x == 400)
        #expect(nonIslandEvents(h.journal.events).compactMap(isCanvasUpdated).map(\.objectID) == ["store"])

        // And so is a rename of a model node's label.
        h.journal.reset()
        let label = try #require(scene.first { $0.containerId == "auth" })
        var renamed = echoed(label)
        renamed.text = "Check the card"
        let authRect = echoed(try #require(scene.first { $0.id == "auth" && $0.type == "rectangle" }))
        await h.coordinator.handleIslandChange(elements: [authRect, renamed], appStateVersion: 5)
        #expect(h.coordinator.document["auth"]?.label == "Check the card")
        #expect(h.coordinator.document["auth"]?.author == .user)
    }

    @Test("moving a model node in the island makes its position user-owned")
    @MainActor
    func movingModelNodeProtectsItsPositionFromLaterModelLayout() async throws {
        let node = CanvasObject(
            id: "n1", kind: .node,
            frame: BoardRect(x: 10, y: 20, width: 100, height: 60),
            label: "Login", revision: 2, author: .model
        )
        let h = Harness(events: [try createdEvent(node)])
        h.journal.reset()
        let rendered = try #require(ElementMapping.render([node]).first { $0.type == "rectangle" })
        var moved = echoed(rendered)
        moved.x = 700
        moved.y = 800

        await h.coordinator.handleIslandChange(elements: [moved], appStateVersion: 1)
        #expect(h.coordinator.document["n1"]?.author == .user)
        #expect(h.coordinator.document["n1"]?.frame.origin == BoardPoint(x: 700, y: 800))
    }

    @Test @MainActor
    func decorationIsCountedNeverJournaled() async {
        let h = Harness(events: [])
        h.journal.reset()

        let scribble = IslandElement(id: "d1", type: "freedraw", x: 0, y: 0, width: 10, height: 10)
        await h.coordinator.handleIslandChange(elements: [scribble], appStateVersion: 2)

        #expect(h.coordinator.decorationsSkipped == 1)
        // Still no OBJECT for a scribble (S7's conventions are unchanged) —
        // but the scribble is now stored in the island's scene, which is the
        // whole point of VOI-43. See `sceneEventIDs` for the split.
        #expect(nonIslandEvents(h.journal.events).isEmpty)
        #expect(sceneEventIDs(h.journal.events) == ["island-main"])
        await h.coordinator.flushNarration(reason: .turnBoundary)
        #expect(h.narrations.sentences.isEmpty)
    }

    // MARK: Model writes → scene render

    @Test @MainActor
    func modelWriteRendersAndPushesUpdateSceneThroughTheHostModel() {
        let h = Harness(events: [])

        // Probe F3 discipline, inherited from the host model: nothing is
        // delivered before the page says ready — the open render is queued.
        #expect(h.outbound.messages.isEmpty)
        h.coordinator.islandHost.handle(inbound: .unknown(type: "ready", raw: Data()))
        #expect(h.outbound.updateScenes.count == 1)

        let node = CanvasObject(
            id: "n9", kind: .node,
            frame: BoardRect(x: 1, y: 2, width: 30, height: 20),
            label: "API", author: .model
        )
        let result = h.coordinator.applyModelWrite(
            CanvasWrite(op: .create(node), baseRevision: nil, author: .model)
        )

        #expect(result == .applied(newRevision: 0))
        #expect(h.outbound.updateScenes.count == 2)
        #expect(h.outbound.updateScenes.last?.contains("\"n9\"") == true)
        #expect(h.journal.events.compactMap(isCanvasCreated).contains { $0.objectID == "n9" })
    }

    // MARK: Remount after cold (S5c)

    /// The gap S5b left. Going cold destroys the WKWebView and `reset()`s the
    /// model; the queue that survives the reset is EMPTY, because everything
    /// in it was already delivered to the page that just died. The next page
    /// therefore loads blank unless something re-pushes — so ready is a
    /// re-render trigger, not just a queue flush.
    @Test @MainActor
    func remountAfterColdRePushesTheWholeSceneOnTheSecondReady() throws {
        let node = CanvasObject(
            id: "n1", kind: .node,
            frame: BoardRect(x: 10, y: 20, width: 100, height: 60),
            label: "Login", revision: 2, author: .model
        )
        let island = CanvasObject(
            id: "isl-1", kind: .island,
            frame: BoardRect(x: 200, y: 200, width: 400, height: 300),
            revision: 0, author: .model,
            island: CanvasObject.IslandPayload(minimized: false)
        )
        let h = Harness(events: [try createdEvent(node), try createdEvent(island)])
        let host = h.coordinator.islandHost

        // First mount. Nothing before ready (probe F3), the scene on ready.
        #expect(h.outbound.updateScenes.isEmpty)
        host.beginLoad()
        host.handleLoadFinished()
        host.handle(inbound: .unknown(type: "ready", raw: Data()))
        #expect(h.outbound.updateScenes.count == 1)
        let firstScene = try #require(h.outbound.updateScenes.last)
        #expect(firstScene.contains("\"n1\""))

        // Cold: `IslandWebHost.dismantleNSView` → `releaseFromViewTree` →
        // `teardownWebView` → `model.reset()`. This is that, exactly.
        host.reset()
        #expect(host.state == .unloaded)

        // Remount: a brand new web view, a brand new page, a second ready.
        host.beginLoad()
        host.handleLoadFinished()
        host.handle(inbound: .unknown(type: "ready", raw: Data()))

        #expect(h.outbound.updateScenes.count == 2)
        #expect(h.outbound.updateScenes.last == firstScene)
    }

    /// Idempotence of the re-push. The remount's scene comes back through the
    /// page's own `onChange` exactly as the first one did — the echo guard has
    /// to hold on this path too, or every cold/warm cycle would bump every
    /// revision and narrate the model's own hand back at the user.
    @Test @MainActor
    func theRemountRePushEchoesBackWithoutJournalingOrNarrating() async throws {
        let node = CanvasObject(
            id: "n1", kind: .node,
            frame: BoardRect(x: 10, y: 20, width: 100, height: 60),
            label: "Login", revision: 2, author: .model
        )
        let island = CanvasObject(
            id: "isl-1", kind: .island,
            frame: BoardRect(x: 200, y: 200, width: 400, height: 300),
            revision: 0, author: .model,
            island: CanvasObject.IslandPayload(minimized: false)
        )
        let h = Harness(events: [try createdEvent(node), try createdEvent(island)])
        let host = h.coordinator.islandHost

        host.beginLoad()
        host.handleLoadFinished()
        host.handle(inbound: .unknown(type: "ready", raw: Data()))
        host.reset()
        host.beginLoad()
        host.handleLoadFinished()
        host.handle(inbound: .unknown(type: "ready", raw: Data()))
        h.journal.reset()

        // The fresh page repeats the re-pushed scene straight back.
        let scene = ElementMapping.render([try #require(h.coordinator.document["n1"])])
        await h.coordinator.handleIslandChange(elements: scene.map(echoed), appStateVersion: 9)

        // As in `echoBatchNeitherJournals…`: no semantic write, but the
        // page's scene is stored (VOI-43).
        #expect(nonIslandEvents(h.journal.events).isEmpty)
        #expect(h.coordinator.document["n1"]?.revision == 2)
        await h.coordinator.flushNarration(reason: .turnBoundary)
        #expect(h.narrations.sentences.isEmpty)
    }

    /// A straggling second `ready` from the SAME page (no reset in between)
    /// is not a remount — it must not push a second copy of the scene.
    @Test @MainActor
    func aRepeatedReadyWithoutAResetPushesNothingExtra() {
        let h = Harness(events: [])
        let host = h.coordinator.islandHost

        host.beginLoad()
        host.handleLoadFinished()
        host.handle(inbound: .unknown(type: "ready", raw: Data()))
        let after = h.outbound.updateScenes.count
        #expect(after == 1)

        host.handle(inbound: .unknown(type: "ready", raw: Data()))
        #expect(h.outbound.updateScenes.count == after)
    }

    // MARK: Chrome wiring

    @Test @MainActor
    func islandDragCommitJournalsOneUpdate() throws {
        let h = Harness(events: [])
        let sketch = try #require(h.coordinator.canvas.islands.first { $0.island?.islandType == "excalidraw" })
        let islandID = sketch.id
        h.journal.reset()

        let controller = h.coordinator.frameController!
        controller.beginDrag(id: islandID)
        controller.drag(to: BoardPoint(x: 0, y: 0)) // anchors the gesture
        controller.drag(to: BoardPoint(x: 30, y: 10))
        controller.endDrag()

        #expect(h.coordinator.document[islandID]?.frame.origin == BoardPoint(x: 70, y: 50))
        // The canvas model mirrors the document — the base canvas draws
        // island frames from `islands`, so a committed drag must land there.
        #expect(h.coordinator.canvas.islands.first { $0.id == islandID }?.frame.origin == BoardPoint(x: 70, y: 50))

        let updates = h.journal.events.compactMap(isCanvasUpdated)
        #expect(h.journal.events.count == 1)
        #expect(updates.map(\.objectID) == [islandID])
        #expect(updates.first?.author == "user")
    }

    /// N1's load-bearing claim: a NATIVE island is an island like any other.
    /// Nothing about the frame controller, the write seam or the journal
    /// changes because SwiftUI draws the inside instead of a web page — so
    /// dragging a native island journals byte-for-byte the same shape as
    /// dragging the sketch, and the canvas mirror follows it.
    ///
    /// Uses `activity` rather than `talk` — talk is retired (no longer
    /// minted by default; see `NativeIslandCatalogTests`), so a fresh board
    /// no longer has one to drag. Activity is still minted by default and
    /// still native, so it proves the same claim.
    @Test @MainActor
    func aNativeIslandDragJournalsExactlyLikeTheWebIslandDoes() throws {
        let h = Harness(events: [])
        let activity = try #require(h.coordinator.canvas.islands.first { $0.island?.islandType == "activity" })
        let origin = activity.frame.origin
        h.journal.reset()

        let controller = h.coordinator.frameController!
        controller.beginDrag(id: activity.id)
        controller.drag(to: BoardPoint(x: 0, y: 0))
        controller.drag(to: BoardPoint(x: 30, y: 10))
        controller.endDrag()

        let moved = BoardPoint(x: origin.x + 30, y: origin.y + 10)
        #expect(h.coordinator.document[activity.id]?.frame.origin == moved)
        #expect(h.coordinator.canvas.islands.first { $0.id == activity.id }?.frame.origin == moved)
        // The drag moves the island, never resizes it.
        #expect(h.coordinator.document[activity.id]?.frame.size == activity.frame.size)
        // The island payload is untouched by a frame gesture.
        #expect(h.coordinator.document[activity.id]?.island?.islandType == "activity")

        let updates = h.journal.events.compactMap(isCanvasUpdated)
        #expect(h.journal.events.count == 1)
        #expect(updates.map(\.objectID) == [activity.id])
        #expect(updates.first?.author == "user")
    }

    /// Minimize is the other gesture native islands inherit unchanged — and
    /// it is the same write `setDebugIslandVisible(false)` performs, which is
    /// why hiding debug can be a minimize rather than a delete.
    @Test @MainActor
    func aNativeIslandMinimizesThroughTheSameControllerPath() throws {
        let h = Harness(events: [])
        let activity = try #require(h.coordinator.canvas.islands.first { $0.island?.islandType == "activity" })
        h.journal.reset()

        h.coordinator.frameController.toggleMinimized(id: activity.id)

        #expect(h.coordinator.document[activity.id]?.island?.minimized == true)
        #expect(h.journal.events.compactMap(isCanvasUpdated).map(\.objectID) == [activity.id])
    }

    @Test("presenting a minimized island restores its minimized state afterwards")
    @MainActor
    func presentationRestoresMinimizedState() throws {
        let h = Harness(events: [])
        let activity = try #require(h.coordinator.canvas.islands.first { $0.island?.islandType == "activity" })
        h.coordinator.canvas.viewportSize = BoardSize(width: 1200, height: 800)
        h.coordinator.frameController.toggleMinimized(id: activity.id)
        #expect(h.coordinator.document[activity.id]?.island?.minimized == true)
        #expect(h.coordinator.presentIsland(activity.id))
        #expect(h.coordinator.document[activity.id]?.island?.minimized == false)
        h.coordinator.toggleIslandPresentation(activity.id)
        #expect(h.coordinator.document[activity.id]?.island?.minimized == true)
        #expect(h.coordinator.document[activity.id]?.frame == activity.frame)
    }

    // MARK: The full inbound path (VOI-43 lift defect)

    /// The defect the owner hand-ran into: a rectangle drawn in the Sketch
    /// island vanished on a board switch, and the journal held ZERO
    /// `canvasObjectCreated` rows carrying `"kind":"node"` — ever, for any
    /// board. `userChangeBatchLiftsAppliesJournalsAndNarratesOnce` above
    /// already proves the coordinator's own method lifts a bare rectangle,
    /// so this test drives the seam ONE layer up: the decoded message
    /// arriving at `islandHost.handle(inbound:)`, which is exactly what
    /// `IslandWebHost.userContentController` calls in production.
    @Test("a change message delivered through the host model journals the node")
    @MainActor
    func inboundChangeThroughTheHostModelJournalsANode() async {
        let h = Harness(events: [])
        h.coordinator.islandHost.handle(inbound: .unknown(type: "ready", raw: Data()))
        h.journal.reset()

        let rect = IslandElement(id: "e1", type: "rectangle", x: 5, y: 6, width: 50, height: 40)
        h.coordinator.islandHost.handle(inbound: .change(elements: [rect], appStateVersion: 1))
        // The sink hops through a Task; give it the main actor.
        await Task.yield()
        await Task.yield()

        #expect(h.coordinator.document["user-e1"]?.kind == .node)
        #expect(h.journal.events.compactMap(isCanvasCreated).map(\.objectID) == ["user-e1"])
    }

    /// The wire-shaped version of the same defect: the FULL Excalidraw
    /// element literal a user-drawn rectangle actually is (every field the
    /// island probe recorded, `docs/superpowers/probes/
    /// 2026-09-01-island-probe.md` step 2), decoded exactly the way
    /// `IslandWebHost.userContentController` decodes it, then handed to the
    /// host model. If the decode drops the batch, nothing is journaled.
    @Test("a real user-drawn rectangle, decoded from the wire, journals a node")
    @MainActor
    func realWireChangeMessageJournalsANode() async throws {
        let json = """
        {"type":"change","appStateVersion":1,"elements":[{
          "id":"Qk3n","type":"rectangle","x":120.5,"y":88.25,"width":210,"height":140,
          "angle":0,"strokeColor":"#1e1e1e","backgroundColor":"transparent",
          "fillStyle":"solid","strokeWidth":2,"strokeStyle":"solid","roughness":1,
          "opacity":100,"groupIds":[],"frameId":null,"index":"a0",
          "roundness":{"type":3},"seed":1234567,"version":42,"versionNonce":987654,
          "isDeleted":false,"boundElements":null,"updated":1788352503260,
          "link":null,"locked":false
        }]}
        """
        let inbound = try JSONDecoder().decode(IslandInbound.self, from: Data(json.utf8))

        let h = Harness(events: [])
        h.coordinator.islandHost.handle(inbound: .unknown(type: "ready", raw: Data()))
        h.journal.reset()

        h.coordinator.islandHost.handle(inbound: inbound)
        await Task.yield()
        await Task.yield()

        #expect(h.journal.events.compactMap(isCanvasCreated).map(\.objectID) == ["user-Qk3n"])
    }

    // MARK: Model batch writes (VOI-43)

    @Test("a model batch journals every write and pushes exactly one scene")
    @MainActor
    func modelBatchJournalsAndPushesOnce() throws {
        let h = Harness(events: [])
        // The page has to say ready before a push is actually delivered
        // (rather than queued) — same discipline as `modelWriteRenders…`.
        h.coordinator.islandHost.handle(inbound: .unknown(type: "ready", raw: Data()))
        h.journal.reset()
        let scenesBefore = h.outbound.updateScenes.count
        let a = CanvasObject(id: "auth", kind: .node, frame: BoardRect(x: 0, y: 0, width: 180, height: 64), label: "Auth", author: .model)
        let b = CanvasObject(id: "store", kind: .node, frame: BoardRect(x: 0, y: 200, width: 180, height: 64), label: "Store", author: .model)
        let e = CanvasObject(id: "edge:auth->store", kind: .edge, frame: .zero, author: .model, edge: .init(from: "auth", to: "store"))
        let result = h.coordinator.applyModelWriteBatch([
            CanvasWrite(op: .create(a), baseRevision: nil, author: .model),
            CanvasWrite(op: .create(b), baseRevision: nil, author: .model),
            CanvasWrite(op: .create(e), baseRevision: nil, author: .model),
        ])
        guard case .applied = result else { Issue.record("expected .applied, got \(result)"); return }
        #expect(h.journal.events.compactMap(isCanvasCreated).map(\.objectID).sorted() == ["auth", "edge:auth->store", "store"])
        #expect(h.outbound.updateScenes.count == scenesBefore + 1, "one scene push for the whole batch")
        #expect(h.coordinator.document["auth"]?.author == .model)
    }

    @Test("a stale batch writes nothing, journals nothing, renders nothing")
    @MainActor
    func staleBatchIsAtomic() throws {
        let h = Harness(events: [])
        // Ready, so a real push (if the batch wrongly delivered one) would
        // actually land in `outbound` instead of just sitting queued.
        h.coordinator.islandHost.handle(inbound: .unknown(type: "ready", raw: Data()))
        let a = CanvasObject(id: "auth", kind: .node, frame: .zero, label: "Auth", author: .model)
        _ = h.coordinator.applyModelWrite(CanvasWrite(op: .create(a), baseRevision: nil, author: .model))
        h.journal.reset()
        let scenesBefore = h.outbound.updateScenes.count
        var renamed = a; renamed.label = "Renamed"
        let fresh = CanvasObject(id: "store", kind: .node, frame: .zero, label: "Store", author: .model)
        let result = h.coordinator.applyModelWriteBatch([
            CanvasWrite(op: .create(fresh), baseRevision: nil, author: .model),
            CanvasWrite(op: .update(renamed), baseRevision: 99, author: .model), // wrong belief
        ])
        guard case let .stale(currents) = result else { Issue.record("expected .stale"); return }
        #expect(currents.map(\.id) == ["auth"])
        #expect(h.coordinator.document["store"] == nil, "the good write did not land either")
        #expect(h.journal.events.isEmpty)
        #expect(h.outbound.updateScenes.count == scenesBefore)
    }

    @Test("the summary reflects the document and onDocumentChanged fires per journaled write")
    @MainActor
    func summaryAndChangeHook() {
        let h = Harness(events: [])
        var fired = 0
        h.coordinator.onDocumentChanged = { fired += 1 }
        let a = CanvasObject(id: "auth", kind: .node, frame: .zero, label: "Auth", author: .model)
        _ = h.coordinator.applyModelWriteBatch([CanvasWrite(op: .create(a), baseRevision: nil, author: .model)])
        #expect(fired == 1)
        #expect(h.coordinator.summary.nodes.map(\.id) == ["auth"])
    }
}

// MARK: - Durable scenario state (MVP P2)

@Suite("BoardCanvasCoordinator — durable scenario state")
struct BoardCanvasScenarioStateTests {

    @MainActor
    private func documentHarness() -> Harness {
        let h = Harness(events: [])
        _ = h.coordinator.mintIsland(
            id: "answer-scenario", type: "openui", title: "Scenario",
            document: IslandDocument(
                text: "root = Card([])\ninput = Slider(\"x\")",
                revision: 7,
                source: .authored(jobID: UUID(), model: "m")
            ),
            parentIslandID: nil
        )
        return h
    }

    @MainActor
    private func scenario(_ x: Double = 4) -> IslandDocument.ScenarioState {
        .init(statementID: "input", schemaKey: "{\"fn\":\"f\"}", values: ["x": x])
    }

    @Test("scenario changes journal independently, survive reopen, and leave authored DSL untouched")
    @MainActor
    func scenarioJournalRoundTripsWithoutChangingTheDocument() throws {
        let h = documentHarness()
        let before = try #require(h.coordinator.document["answer-scenario"]?.island?.document)
        let createEvents = h.journal.events
        h.journal.reset()

        let result = h.coordinator.updateScenario(
            islandID: "answer-scenario", statementID: "input",
            schemaKey: "{\"fn\":\"f\"}", values: ["x": 4]
        )
        guard case .applied = result else { Issue.record("expected applied, got \(result)"); return }
        let after = try #require(h.coordinator.document["answer-scenario"]?.island?.document)
        #expect(after.text == before.text)
        #expect(after.revision == before.revision)
        #expect(after.scenarios == [scenario()])
        #expect(h.journal.events.count == 1)

        let reopened = Harness(events: createEvents + h.journal.events)
        let restored = try #require(reopened.coordinator.document["answer-scenario"]?.island?.document)
        #expect(restored.text == before.text)
        #expect(restored.revision == before.revision)
        #expect(restored.scenarios == [scenario()])
    }

    @Test("a repeated scenario value has no journal or page-write echo")
    @MainActor
    func repeatedScenarioIsACompleteNoOp() {
        let h = documentHarness()
        let host = h.coordinator.host(for: "answer-scenario")
        host.handle(inbound: .unknown(type: "ready", raw: Data()))
        h.journal.reset()
        h.outbound.reset()

        _ = h.coordinator.updateScenario(
            islandID: "answer-scenario", statementID: "input",
            schemaKey: "{\"fn\":\"f\"}", values: ["x": 4]
        )
        #expect(h.journal.events.count == 1)
        #expect(h.outbound.messages.isEmpty, "the page already owns the slider value")

        h.journal.reset()
        _ = h.coordinator.updateScenario(
            islandID: "answer-scenario", statementID: "input",
            schemaKey: "{\"fn\":\"f\"}", values: ["x": 4]
        )
        #expect(h.journal.events.isEmpty)
        #expect(h.outbound.messages.isEmpty)
    }

    @Test("stale and malformed scenario messages do not mutate or journal state")
    @MainActor
    func inboundScenarioRequiresCurrentDocumentAndBoundedFiniteValues() throws {
        let h = documentHarness()
        let host = h.coordinator.host(for: "answer-scenario")
        let before = try #require(h.coordinator.document["answer-scenario"]?.island?.document)
        h.journal.reset()

        host.handle(inbound: .scenarioChanged(
            statementID: "input", schemaKey: "schema", values: ["x": 2], documentText: "stale DSL"
        ))
        host.handle(inbound: .scenarioChanged(
            statementID: "input", schemaKey: "schema", values: ["x": .infinity], documentText: before.text
        ))
        host.handle(inbound: .scenarioChanged(
            statementID: "input", schemaKey: "schema", values: Dictionary(uniqueKeysWithValues: (0..<65).map { ("v\($0)", Double($0)) }), documentText: before.text
        ))
        host.handle(inbound: .scenarioChanged(
            statementID: "input", schemaKey: String(repeating: "s", count: 65_537), values: ["x": 2], documentText: before.text
        ))

        #expect(h.coordinator.document["answer-scenario"]?.island?.document == before)
        #expect(h.journal.events.isEmpty)

        // This final valid message proves the same real host route forwards
        // accepted state to the coordinator rather than merely ignoring all
        // scenario traffic.
        host.handle(inbound: .scenarioChanged(
            statementID: "input", schemaKey: "schema", values: ["x": 2], documentText: before.text
        ))
        #expect(h.coordinator.document["answer-scenario"]?.island?.document?.scenarios
            == [.init(statementID: "input", schemaKey: "schema", values: ["x": 2])])
        #expect(h.journal.events.count == 1)
    }

    @Test("ready and document replacement restore scenarios, while slider saves never resend DSL")
    @MainActor
    func readyAndReplacementPushScenarioStateOnlyAtRestoreBoundaries() {
        let h = documentHarness()
        _ = h.coordinator.updateScenario(
            islandID: "answer-scenario", statementID: "input",
            schemaKey: "{\"fn\":\"f\"}", values: ["x": 4]
        )
        let host = h.coordinator.host(for: "answer-scenario")
        h.outbound.reset()
        host.handle(inbound: .unknown(type: "ready", raw: Data()))
        #expect(h.outbound.messages.contains { message in
            guard case let .setScenarioValues(states) = message else { return false }
            return states == [scenario()]
        })

        h.outbound.reset()
        _ = h.coordinator.updateDocument(islandID: "answer-scenario", journal: true) { $0.text = "root = Card([input])" }
        #expect(h.outbound.messages.contains { if case .setDocument = $0 { return true }; return false })
        #expect(h.outbound.messages.contains { message in
            guard case let .setScenarioValues(states) = message else { return false }
            return states == [scenario()]
        })

        h.outbound.reset()
        _ = h.coordinator.updateScenario(
            islandID: "answer-scenario", statementID: "input",
            schemaKey: "{\"fn\":\"f\"}", values: ["x": 9]
        )
        #expect(!h.outbound.messages.contains { if case .setDocument = $0 { return true }; return false })
        #expect(h.outbound.messages.isEmpty)
    }
}

// MARK: - Scene persistence (VOI-43)

/// The owner's hand-run requirement, stated as tests: *"every time anything
/// happens on the board, you store the state of the board … and when people
/// switch boards, just pull the last known state of the board."*
///
/// The defect these pin: `ElementMapping.lift` recognises rectangles, bound
/// arrows and bound text and files EVERYTHING else as decoration — kept in
/// the page, never journaled. `pushScene` then rendered only the lifted
/// objects, so on a board switch (which rebuilds the screen and remounts the
/// island) every ellipse, diamond, line, freehand stroke, unbound text and
/// the person's own scroll position disappeared.
@Suite("BoardCanvasCoordinator — the whole scene is stored and restored")
struct BoardCanvasScenePersistenceTests {

    /// A rectangle (lifts to a node), an ellipse (decoration) and a freehand
    /// stroke (decoration), as the page would post them.
    private static func mixedBatch() -> [IslandElement] {
        [
            IslandElement(id: "rect-1", type: "rectangle", x: 10, y: 10, width: 100, height: 60),
            IslandElement(id: "ell-1", type: "ellipse", x: 200, y: 10, width: 80, height: 80),
            IslandElement(id: "draw-1", type: "freedraw", x: 0, y: 300, width: 40, height: 40),
        ]
    }

    private static let viewport = IslandScene.AppState(scrollX: -120, scrollY: 44, zoom: 1.5)

    /// The raw page bytes for `mixedBatch` — including the `points` array a
    /// freehand stroke needs and `IslandElement` deliberately drops.
    private static let mixedBatchJSON = """
    [{"id":"rect-1","type":"rectangle","x":10,"y":10,"width":100,"height":60},
     {"id":"ell-1","type":"ellipse","x":200,"y":10,"width":80,"height":80},
     {"id":"draw-1","type":"freedraw","x":0,"y":300,"width":40,"height":40,
      "points":[[0,0],[10,12],[40,40]]}]
    """

    private static func elementIDs(_ json: String) throws -> [String] {
        let value = try JSONSerialization.jsonObject(with: Data(json.utf8))
        let array = try #require(value as? [[String: Any]])
        return array.compactMap { $0["id"] as? String }
    }

    private static func element(_ json: String, id: String) throws -> [String: Any] {
        let value = try JSONSerialization.jsonObject(with: Data(json.utf8))
        let array = try #require(value as? [[String: Any]])
        return try #require(array.first { $0["id"] as? String == id })
    }

    // MARK: One node lifted, the whole scene stored

    @Test("a rectangle + ellipse + freehand journals ONE node and one whole-scene island update")
    @MainActor
    func mixedBatchJournalsOneNodeAndOneScene() async throws {
        let h = Harness(events: [])
        h.journal.reset()

        await h.coordinator.handleIslandChange(
            elements: Self.mixedBatch(), appStateVersion: 1,
            appState: Self.viewport, elementsJSON: Self.mixedBatchJSON
        )

        // S7's lift rule 4 covers rectangle AND ellipse, so both of those
        // become nodes; the freehand stroke is decoration and becomes
        // nothing. That is unchanged by VOI-43 — the lift conventions are
        // not what this work touches.
        let created = h.journal.events.compactMap(isCanvasCreated).map(\.objectID).sorted()
        #expect(created == ["user-ell-1", "user-rect-1"])

        // …and the whole page state, stored on the sketch island as one
        // journaled update carrying all three elements and the viewport.
        #expect(sceneEventIDs(h.journal.events) == ["island-main"])
        let scene = try #require(storedScene(h.coordinator))
        #expect(try Self.elementIDs(scene.elementsJSON).sorted() == ["draw-1", "ell-1", "rect-1"])
        #expect(scene.scrollX == -120)
        #expect(scene.scrollY == 44)
        #expect(scene.zoom == 1.5)
        // The freehand's `points` survived — this is why the raw page bytes
        // are stored rather than a re-encode of the lossy `IslandElement`.
        let freehand = try Self.element(scene.elementsJSON, id: "draw-1")
        #expect(freehand["points"] != nil)
    }

    @Test("an identical second change journals nothing more")
    @MainActor
    func identicalChangeIsCoalesced() async throws {
        let h = Harness(events: [])
        await h.coordinator.handleIslandChange(
            elements: Self.mixedBatch(), appStateVersion: 1,
            appState: Self.viewport, elementsJSON: Self.mixedBatchJSON
        )
        h.journal.reset()

        await h.coordinator.handleIslandChange(
            elements: Self.mixedBatch(), appStateVersion: 2,
            appState: Self.viewport, elementsJSON: Self.mixedBatchJSON
        )

        #expect(h.journal.events.isEmpty, "same elements, same viewport — nothing to store")
    }

    /// Wave 2 (whiteboard highlight review, owner's ruling): a scroll is not
    /// an edit, and it is kept. A show's scroll or the person's pan is
    /// journaled as a view record (`author: "view"`): replay restores the
    /// exact view, and nothing reads it as someone editing the board.
    @Test("a moved viewport alone is a view record: never an edit, and replay restores it")
    @MainActor
    func aMovedViewportIsAViewRecord() async throws {
        let h = Harness(events: [])
        await h.coordinator.handleIslandChange(
            elements: Self.mixedBatch(), appStateVersion: 1,
            appState: Self.viewport, elementsJSON: Self.mixedBatchJSON
        )
        let before = BoardContextBuilder.provenance(fromJournal: h.journal.events)[h.coordinator.sketchIslandID]
        let edits = h.journal.events.count

        await h.coordinator.handleIslandChange(
            elements: Self.mixedBatch(), appStateVersion: 2,
            appState: IslandScene.AppState(scrollX: 0, scrollY: 0, zoom: 2),
            elementsJSON: Self.mixedBatchJSON
        )

        let added = Array(h.journal.events.dropFirst(edits))
        #expect(added.compactMap(isCanvasUpdated).map(\.author) == ["view"], "one view record, no edit")
        let after = BoardContextBuilder.provenance(fromJournal: h.journal.events)[h.coordinator.sketchIslandID]
        #expect(after?.lastEditedBy == before?.lastEditedBy, "a pan changed who last edited the board")
        #expect(after?.updated == before?.updated)

        let replayed = Harness(events: h.journal.events)
        #expect(storedScene(replayed.coordinator)?.zoom == 2, "relaunch lost the view")
        #expect(storedScene(replayed.coordinator)?.scrollX == 0)
    }

    /// Wave 2, whiteboard highlight: a shown whiteboard element is marked by
    /// the page's own `show`, not by re-pushing the scene (which zooms to fit).
    @Test("a whiteboard address sends show to the whiteboard host, and the list form encodes blockIDs")
    @MainActor
    func whiteboardShowGoesToTheWhiteboardHost() async throws {
        let h = Harness(events: [])
        let sketch = h.coordinator.sketchIslandID
        h.coordinator.islandHost.handle(inbound: .unknown(type: "ready", raw: Data()))
        h.outbound.reset()

        #expect(h.coordinator.canvas.show(Address(surface: sketch, part: "e1")))
        #expect(h.outbound.messages.contains(.show(blockID: "e1", emphasis: .highlight)))
        #expect(!h.outbound.messages.contains { message in
            if case .updateScene = message { return true } else { return false }
        }, "a show re-pushed the scene")

        h.outbound.reset()
        h.coordinator.showParts([Address(surface: sketch, part: "e1"), Address(surface: sketch, part: "e2")],
                                emphasis: .pulse)
        #expect(h.outbound.messages == [.showMany(blockIDs: ["e1", "e2"], emphasis: .pulse)])

        let data = try JSONEncoder().encode(IslandOutbound.showMany(blockIDs: ["e1", "e2"], emphasis: .pulse))
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object["type"] as? String == "show")
        #expect(object["blockIDs"] as? [String] == ["e1", "e2"])
        #expect(object["emphasis"] as? String == "pulse")
        #expect(try JSONDecoder().decode(IslandOutbound.self, from: data)
                == .showMany(blockIDs: ["e1", "e2"], emphasis: .pulse))
    }

    @Test("storing the scene narrates nothing about the island")
    @MainActor
    func theSceneWriteNeverNarrates() async throws {
        let h = Harness(events: [])
        await h.coordinator.handleIslandChange(
            elements: [IslandElement(id: "draw-1", type: "freedraw", x: 0, y: 0, width: 4, height: 4)],
            appStateVersion: 1, appState: Self.viewport,
            elementsJSON: #"[{"id":"draw-1","type":"freedraw","x":0,"y":0,"width":4,"height":4}]"#
        )
        await h.coordinator.flushNarration(reason: .turnBoundary)
        #expect(h.narrations.sentences.isEmpty)
    }

    // MARK: Restore

    /// The board switch, end to end: the journal written by the batch above
    /// is replayed into a FRESH coordinator (exactly what `.id(board.id)`
    /// rebuilding the screen does), and the first `ready` has to put the
    /// whole drawing back — not just the one shape the lift understood.
    @Test("after reopening from the journal, the first ready pushes all three elements and the viewport")
    @MainActor
    func reopenPushesTheWholeSceneBack() async throws {
        let first = Harness(events: [])
        await first.coordinator.handleIslandChange(
            elements: Self.mixedBatch(), appStateVersion: 1,
            appState: Self.viewport, elementsJSON: Self.mixedBatchJSON
        )

        let reopened = Harness(events: first.journal.events)
        #expect(reopened.outbound.updateScenes.isEmpty, "nothing before ready — probe F3")
        reopened.coordinator.islandHost.handle(inbound: .unknown(type: "ready", raw: Data()))

        let pushed = try #require(reopened.outbound.updateScenes.last)
        let ids = try Self.elementIDs(pushed)
        #expect(ids.contains("draw-1"), "the freehand — pure decoration — survived the board switch")
        #expect(ids.count == 3, "three elements in, three elements out: \(ids)")

        // The two lifted shapes come back as their RENDERED elements —
        // journal truth wins for anything the canvas has a name for, and the
        // element takes the object's minted id. Each appears exactly once:
        // the merge has to recognise that the page's unstamped `rect-1` and
        // the rendered `user-rect-1` are the same shape, or the board would
        // gain a duplicate on every switch.
        for (element, object) in [("rect-1", "user-rect-1"), ("ell-1", "user-ell-1")] {
            #expect(!ids.contains(element), "the unstamped original was replaced, not kept beside")
            let rendered = try Self.element(pushed, id: object)
            let stamp = try #require(rendered["customData"] as? [String: Any])
            #expect(stamp["id"] as? String == object)
        }

        // The freehand comes back verbatim — no stamp invented, and the
        // `points` array `IslandElement` drops is still there.
        let freehand = try Self.element(pushed, id: "draw-1")
        #expect(freehand["customData"] == nil)
        #expect(freehand["points"] != nil)

        // …and the viewport rides along.
        #expect(reopened.outbound.updateSceneAppStates.last == .some(Self.viewport))
    }

    @Test("a model batch pushes a scene that still contains the ellipse and the freehand")
    @MainActor
    func aModelBatchKeepsTheDecorations() async throws {
        let h = Harness(events: [])
        h.coordinator.islandHost.handle(inbound: .unknown(type: "ready", raw: Data()))
        await h.coordinator.handleIslandChange(
            elements: Self.mixedBatch(), appStateVersion: 1,
            appState: Self.viewport, elementsJSON: Self.mixedBatchJSON
        )

        let auth = CanvasObject(
            id: "auth", kind: .node, frame: BoardRect(x: 500, y: 500, width: 180, height: 64),
            label: "Auth", author: .model
        )
        _ = h.coordinator.applyModelWriteBatch([
            CanvasWrite(op: .create(auth), baseRevision: nil, author: .model)
        ])

        let pushed = try #require(h.outbound.updateScenes.last)
        let ids = try Self.elementIDs(pushed)
        #expect(ids.contains("user-ell-1"), "the ellipse is still on the board")
        #expect(ids.contains("draw-1"), "and so is the freehand stroke")
        #expect(ids.contains("auth"), "the new model node was appended")
    }

    @Test("a shape erased in the island deletes its object and never comes back")
    @MainActor
    func anErasedShapeDeletesItsObjectAndStaysGone() async throws {
        let h = Harness(events: [])
        h.coordinator.islandHost.handle(inbound: .unknown(type: "ready", raw: Data()))

        // Two shapes and an arrow between them, drawn by hand: a node, a
        // second node, and the edge the lift mints from the bound arrow.
        let rect = IslandElement(id: "rect-1", type: "rectangle", x: 10, y: 10, width: 100, height: 60)
        let ell = IslandElement(id: "ell-1", type: "ellipse", x: 200, y: 10, width: 80, height: 80)
        let arrow = IslandElement(
            id: "arr-1", type: "arrow", x: 110, y: 40, width: 90, height: 10,
            startBindingElementID: "rect-1", endBindingElementID: "ell-1"
        )
        await h.coordinator.handleIslandChange(
            elements: [rect, ell, arrow], appStateVersion: 1, appState: Self.viewport,
            elementsJSON: #"[{"id":"rect-1","type":"rectangle","x":10,"y":10,"width":100,"height":60},{"id":"ell-1","type":"ellipse","x":200,"y":10,"width":80,"height":80},{"id":"arr-1","type":"arrow","x":110,"y":40,"width":90,"height":10}]"#
        )
        let nodeID = "user-rect-1"
        let edgeID = "user-arr-1"
        #expect(h.coordinator.document[nodeID]?.kind == .node)
        #expect(h.coordinator.document[edgeID]?.kind == .edge)

        // The person erases the rectangle. Excalidraw does not remove it
        // from the scene — it stamps `isDeleted` and unbinds the arrow.
        var deadRect = rect
        deadRect.isDeleted = true
        var deadArrow = arrow
        deadArrow.isDeleted = true
        deadArrow.startBindingElementID = nil
        deadArrow.endBindingElementID = nil
        await h.coordinator.handleIslandChange(
            elements: [deadRect, ell, deadArrow], appStateVersion: 2, appState: Self.viewport,
            elementsJSON: #"[{"id":"rect-1","type":"rectangle","x":10,"y":10,"width":100,"height":60,"isDeleted":true},{"id":"ell-1","type":"ellipse","x":200,"y":10,"width":80,"height":80},{"id":"arr-1","type":"arrow","x":110,"y":40,"width":90,"height":10,"isDeleted":true}]"#
        )

        #expect(h.coordinator.document[nodeID] == nil, "the erased rectangle's object is gone")
        #expect(h.coordinator.document[edgeID] == nil, "and its edge went with it")

        // …and it stays gone: the next push must not resurrect the element.
        let pushed = try #require(h.outbound.updateScenes.last)
        let ids = try Self.elementIDs(pushed)
        #expect(!ids.contains(nodeID), "no rendered element for a deleted node: \(ids)")
    }

    /// VOI-43 (owner's hand-run 2026-09-04): erasing a shape reached the
    /// document but said NOTHING to the model — the coalescer only carried
    /// after-states, and a deletion has none, so the person asking "can you
    /// see I deleted something?" was answered from a prompt that never
    /// mentioned it.
    @Test("erasing a labelled node narrates the deletion by name")
    @MainActor
    func erasingANodeNarratesTheDeletion() async throws {
        let node = CanvasObject(
            id: "n1", kind: .node,
            frame: BoardRect(x: 10, y: 20, width: 100, height: 60),
            label: "Vector DB", revision: 2, author: .model
        )
        let h = Harness(events: [try createdEvent(node)])
        h.journal.reset()

        // Excalidraw keeps the erased element in the scene, stamped.
        let dead = IslandElement(
            id: "e1", type: "rectangle", x: 10, y: 20, width: 100, height: 60,
            customData: ["id": "n1", "kind": "node", "author": "model"],
            isDeleted: true
        )
        await h.coordinator.handleIslandChange(elements: [dead], appStateVersion: 1)

        #expect(h.coordinator.document["n1"] == nil, "the erase must reach the document")

        await h.coordinator.flushNarration(reason: .turnBoundary)
        #expect(h.narrations.sentences == ["user removed Vector DB"],
                "the model hears about a deletion, or it cannot answer \"did you see I deleted something?\"")
    }

    @Test("deleting an object drops its element while decorations survive")
    @MainActor
    func deletingAnObjectDropsOnlyItsElement() async throws {
        let h = Harness(events: [])
        h.coordinator.islandHost.handle(inbound: .unknown(type: "ready", raw: Data()))
        await h.coordinator.handleIslandChange(
            elements: Self.mixedBatch(), appStateVersion: 1,
            appState: Self.viewport, elementsJSON: Self.mixedBatchJSON
        )
        let node = try #require(h.coordinator.document["user-rect-1"])

        _ = h.coordinator.applyModelWrite(
            CanvasWrite(op: .delete(id: node.id), baseRevision: node.revision, author: .model)
        )

        let pushed = try #require(h.outbound.updateScenes.last)
        let ids = try Self.elementIDs(pushed)
        #expect(!ids.contains("rect-1"), "the deleted node's element is gone")
        #expect(!ids.contains("user-rect-1"), "and so is its rendered twin")
        #expect(ids.contains("user-ell-1"), "the other node is untouched")
        #expect(ids.contains("draw-1"), "decoration is untouched by a document delete")
    }

    /// VOI-43 (owner's hand-run 2026-09-03): a model write must never move
    /// the person's viewport. The stored viewport is a RESTORE — it belongs
    /// to the first push after `ready` and to nothing else.
    @Test("only the ready push carries the viewport; a model batch push carries none")
    @MainActor
    func onlyTheReadyPushRestoresTheViewport() async throws {
        let first = Harness(events: [])
        await first.coordinator.handleIslandChange(
            elements: Self.mixedBatch(), appStateVersion: 1,
            appState: Self.viewport, elementsJSON: Self.mixedBatchJSON
        )

        let reopened = Harness(events: first.journal.events)
        reopened.coordinator.islandHost.handle(inbound: .unknown(type: "ready", raw: Data()))
        #expect(reopened.outbound.updateSceneAppStates.last == .some(Self.viewport),
                "the restore rides on the ready push")

        let node = CanvasObject(
            id: "auth", kind: .node, frame: BoardRect(x: 500, y: 500, width: 180, height: 64),
            label: "Auth", author: .model
        )
        _ = reopened.coordinator.applyModelWriteBatch([
            CanvasWrite(op: .create(node), baseRevision: nil, author: .model)
        ])
        #expect(reopened.outbound.updateSceneAppStates.last == .some(nil),
                "a model write leaves the viewport alone")

        _ = reopened.coordinator.applyModelWrite(
            CanvasWrite(op: .create(CanvasObject(
                id: "second", kind: .node,
                frame: BoardRect(x: 600, y: 600, width: 100, height: 40),
                label: "Second", author: .model
            )), baseRevision: nil, author: .model)
        )
        #expect(reopened.outbound.updateSceneAppStates.last == .some(nil))
    }

    /// Wave 2 (whiteboard highlight): what Canvas draws is lit, the way an
    /// amended island block is shown. The page's show scrolls the elements
    /// into view itself, so the scene push scrolls nowhere (one scroll,
    /// not two). A single new element goes out as `show`.
    @Test("a model write lights the element it just created, and the scene push does not scroll too")
    @MainActor
    func aModelWriteNamesItsNewElements() throws {
        let h = Harness(events: [])
        h.coordinator.islandHost.handle(inbound: .unknown(type: "ready", raw: Data()))

        _ = h.coordinator.applyModelWriteBatch([
            CanvasWrite(op: .create(CanvasObject(
                id: "auth", kind: .node,
                frame: BoardRect(x: 0, y: 0, width: 10, height: 10),
                label: "Auth", author: .model
            )), baseRevision: nil, author: .model)
        ])
        #expect(h.outbound.messages.last == .show(blockID: "auth", emphasis: .highlight))
    }

    @Test("a model draw that adds two nodes lights both in one showMany; a person's edit lights nothing")
    @MainActor
    func aModelDrawLightsWhatItAdded() async throws {
        let h = Harness(events: [])
        h.coordinator.islandHost.handle(inbound: .unknown(type: "ready", raw: Data()))
        h.outbound.reset()
        _ = h.coordinator.applyModelWriteBatch(["a", "b"].map { id in
            CanvasWrite(op: .create(CanvasObject(
                id: id, kind: .node, frame: BoardRect(x: 0, y: 0, width: 10, height: 10),
                label: id.uppercased(), author: .model
            )), baseRevision: nil, author: .model)
        })
        let shows = h.outbound.messages.filter { message in
            switch message { case .show, .showMany: true; default: false }
        }
        #expect(shows == [.showMany(blockIDs: ["a", "b"], emphasis: .highlight)])

        h.outbound.reset()
        let rect = IslandElement(id: "e1", type: "rectangle", x: 5, y: 6, width: 50, height: 40)
        await h.coordinator.handleIslandChange(elements: [rect], appStateVersion: 1)
        #expect(!h.outbound.messages.contains { message in
            switch message { case .show, .showMany: true; default: false }
        }, "a person's own edit was lit")
    }

    /// VOI-227: pointing at a whiteboard element is the same call as pointing
    /// at an island block, and it never takes the trackpad. Since the
    /// whiteboard highlight (Wave 2) it reaches the page as `show`, the way an
    /// island block does.
    @Test("showing a whiteboard address shows that element on the page and takes no input")
    @MainActor
    func showingAWhiteboardElementFocusesIt() throws {
        let h = Harness(events: [])
        h.coordinator.islandHost.handle(inbound: .unknown(type: "ready", raw: Data()))
        _ = h.coordinator.applyModelWriteBatch([
            CanvasWrite(op: .create(CanvasObject(
                id: "auth", kind: .node,
                frame: BoardRect(x: 0, y: 0, width: 10, height: 10),
                label: "Auth", author: .model
            )), baseRevision: nil, author: .model)
        ])
        h.outbound.reset()

        #expect(h.coordinator.canvas.show(Address(surface: h.coordinator.sketchIslandID, part: "auth")))
        #expect(h.outbound.messages == [.show(blockID: "auth", emphasis: .highlight)])
        #expect(h.outbound.updateScenes.isEmpty, "a show re-pushed the scene")
        #expect(h.coordinator.canvas.focusedIslandID == nil)
    }

    /// A page that has gone NaN must not poison the journal with it.
    @Test("a non-finite viewport is never persisted")
    @MainActor
    func aNonFiniteViewportIsNeverPersisted() async throws {
        let h = Harness(events: [])
        await h.coordinator.handleIslandChange(
            elements: Self.mixedBatch(), appStateVersion: 1,
            appState: IslandScene.AppState(scrollX: .nan, scrollY: 3, zoom: 1),
            elementsJSON: Self.mixedBatchJSON
        )
        // The SKETCH island by name, not "whichever island the dictionary
        // hands over first" — a board carries several, and only this one has
        // a scene, so the old spelling passed or failed on hash order.
        let island = try #require(h.coordinator.document[h.coordinator.sketchIslandID])
        let scene = try #require(island.island?.scene)
        #expect(scene.scrollX.isFinite && scene.scrollY.isFinite && scene.zoom.isFinite)
        #expect(scene.zoom > 0)
    }

    @Test("a board with no stored scene pushes exactly what it pushed before VOI-43")
    @MainActor
    func aFreshBoardBehavesExactlyAsBefore() throws {
        let node = CanvasObject(
            id: "n1", kind: .node, frame: BoardRect(x: 10, y: 20, width: 100, height: 60),
            label: "Login", revision: 2, author: .model
        )
        let h = Harness(events: [try createdEvent(node)])
        h.coordinator.islandHost.handle(inbound: .unknown(type: "ready", raw: Data()))

        let pushed = try #require(h.outbound.updateScenes.last)
        let rendered = ElementMapping.render([try #require(h.coordinator.document["n1"])])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let expected = String(data: try encoder.encode(rendered), encoding: .utf8)
        #expect(pushed == expected)
        #expect(h.coordinator.islandHost != nil)
        #expect(h.outbound.updateSceneAppStates.last == .some(nil))
    }
}

// MARK: - Selection (VOI-54, VOI-44)

/// What the two islands say is selected, and what the coordinator does with
/// it. Driven through `host(for:).handle(inbound:)` — the same method
/// `IslandWebHost` calls once it has decoded a page message — so these
/// tests cover the decode's destination, not a Swift-side shortcut.
@Suite("BoardCanvasCoordinator — selection")
struct BoardCanvasSelectionTests {

    @MainActor
    private func withDocumentIsland() -> Harness {
        let h = Harness(events: [])
        _ = h.coordinator.mintIsland(
            id: "answer-1", type: "openui", title: "Answer",
            document: IslandDocument(source: .authored(jobID: UUID(), model: "m")),
            parentIslandID: nil
        )
        return h
    }

    /// One card, one section, one paragraph — enough for
    /// `FollowUpRouter.blockText` to have a block to find and a header to
    /// leave behind.
    private static let openUIDocument = """
    root = Card([header, sections])
    header = CardHeader("Cold start", "Why the first turn is slow")
    sections = SectionBlock([s2])
    s2 = SectionItem("s2", "Forking the parent", [s2body])
    s2body = TextContent("Each look-up forks the parent session.")
    """

    /// VOI-54. What a turn asked with this selection actually carries.
    ///
    /// The page normally sends the text it highlighted, and that is what
    /// travels. When it sends none — a selection it could not describe — the
    /// anchored block's own statements stand in, read out of the island's
    /// document exactly as a `why:` click reads them. Without the fallback
    /// the question reaches the model with no antecedent at all, and "why
    /// does that happen?" on its own is not a question anybody can answer.
    @Test("the turn's selected text is the page's words, else the anchored block's statements")
    @MainActor
    func selectedTextForATurnFallsBackToTheBlock() {
        let h = Harness(events: [])
        _ = h.coordinator.mintIsland(
            id: "answer-1", type: "openui", title: "Answer",
            document: IslandDocument(text: Self.openUIDocument,
                                     source: .authored(jobID: UUID(), model: "m")),
            parentIslandID: nil
        )
        let host = h.coordinator.host(for: "answer-1")

        host.handle(inbound: .selection(blockID: "s2", text: "the lookup lane"))
        #expect(h.coordinator.selectedTextForTurn == "the lookup lane",
                "the page's own words win — they are what was actually highlighted")

        host.handle(inbound: .selection(blockID: "s2", text: nil))
        let fallback = h.coordinator.selectedTextForTurn
        #expect(fallback?.contains("Each look-up forks the parent session.") == true,
                "got \(String(describing: fallback))")
        #expect(fallback?.contains("Cold start") == false,
                "the anchored block stands in, not the whole card")

        // A block the document does not name has nothing to stand in for it,
        // and inventing something would be worse than saying nothing.
        host.handle(inbound: .selection(blockID: "not-a-block", text: nil))
        #expect(h.coordinator.selectedTextForTurn == nil)

        host.handle(inbound: .selection(blockID: nil, text: nil))
        #expect(h.coordinator.selectedTextForTurn == nil)
    }

    @Test("a document island's selection becomes the anchor, and a collapsed one clears it")
    @MainActor
    func documentSelectionSetsAndClearsTheAnchor() {
        let h = withDocumentIsland()

        h.coordinator.host(for: "answer-1").handle(inbound: .selection(blockID: "p1", text: "the lookup lane"))

        #expect(h.coordinator.selectedAnchor == IslandDocument.Anchor(islandID: "answer-1", block: "p1"))
        #expect(h.coordinator.selectedText == "the lookup lane")

        h.coordinator.host(for: "answer-1").handle(inbound: .selection(blockID: nil, text: nil))

        #expect(h.coordinator.selectedAnchor == nil)
        #expect(h.coordinator.selectedText == nil)
    }

    /// The openui page posts on every `mouseup`, and a press in another
    /// island is a collapsed selection in THAT island. It must not wipe a
    /// live selection somewhere else: a person clicking a button in B has not
    /// stopped meaning the paragraph they highlighted in A.
    @Test("a collapse from another island leaves the first island's anchor alone")
    @MainActor
    func aCollapseFromAnotherIslandLeavesTheAnchorAlone() {
        let h = withDocumentIsland()
        _ = h.coordinator.mintIsland(
            id: "answer-2", type: "openui", title: "Answer 2",
            document: IslandDocument(source: .authored(jobID: UUID(), model: "m")),
            parentIslandID: nil
        )
        h.coordinator.host(for: "answer-1").handle(inbound: .selection(blockID: "p1", text: "why"))

        h.coordinator.host(for: "answer-2").handle(inbound: .selection(blockID: nil, text: nil))

        #expect(h.coordinator.selectedAnchor == IslandDocument.Anchor(islandID: "answer-1", block: "p1"))
        #expect(h.coordinator.selectedText == "why")

        h.coordinator.host(for: "answer-1").handle(inbound: .selection(blockID: nil, text: nil))

        #expect(h.coordinator.selectedAnchor == nil)
        #expect(h.coordinator.selectedText == nil)
    }

    /// Bug 8, anchor half. The host sets the selection itself when a
    /// narrated loop is held by a barge-in: the frame the loop stopped on is
    /// what the question being asked over it is about. It is the same state
    /// the page's own selection sets, so the confirmation gate reads it into
    /// the turn's subject without knowing where it came from.
    @Test("the host can set the selection, and it lands where a page's selection lands")
    @MainActor
    func theHostCanSetTheSelection() {
        let h = withDocumentIsland()
        var changes = 0
        h.coordinator.onSelectionChanged = { changes += 1 }

        h.coordinator.select(islandID: "answer-1", blockID: "play")

        #expect(h.coordinator.selectedAnchor == IslandDocument.Anchor(islandID: "answer-1", block: "play"))
        #expect(h.coordinator.selectedText == nil,
                "the host has no highlighted text to report — the block's own statements stand in")
        #expect(changes == 1)
    }

    @Test("removing the island the selection was in clears the anchor")
    @MainActor
    func removalClearsTheAnchor() {
        let h = withDocumentIsland()
        h.coordinator.host(for: "answer-1").handle(inbound: .selection(blockID: "p1", text: "why"))

        _ = h.coordinator.removeIsland(islandID: "answer-1")

        #expect(h.coordinator.selectedAnchor == nil)
    }

    @Test("minimizing the island the selection was in clears the anchor")
    @MainActor
    func minimizeClearsTheAnchor() {
        let h = withDocumentIsland()
        h.coordinator.host(for: "answer-1").handle(inbound: .selection(blockID: "p1", text: "why"))

        _ = h.coordinator.setMinimized(islandID: "answer-1", true)

        #expect(h.coordinator.selectedAnchor == nil)
    }

    /// Focus moving elsewhere is the person looking at something else: the
    /// block they had highlighted is no longer what "this" means.
    @Test("focusing another island, or nothing, clears the anchor")
    @MainActor
    func focusChangeClearsTheAnchor() {
        let h = withDocumentIsland()
        h.coordinator.canvas.capture("answer-1")
        h.coordinator.host(for: "answer-1").handle(inbound: .selection(blockID: "p1", text: "why"))
        #expect(h.coordinator.selectedAnchor != nil, "focusing the island it is in must not clear it")

        h.coordinator.canvas.capture(h.coordinator.sketchIslandID)
        #expect(h.coordinator.selectedAnchor == nil)

        h.coordinator.host(for: "answer-1").handle(inbound: .selection(blockID: "p2", text: "again"))
        h.coordinator.canvas.unfocus()
        #expect(h.coordinator.selectedAnchor == nil)
    }

    @Test("a sketch selection is held by id, mapped to objects, and unknown ids are dropped")
    @MainActor
    func sketchSelectionMapsToObjects() throws {
        let node = CanvasObject(
            id: "n1", kind: .node, frame: BoardRect(x: 0, y: 0, width: 10, height: 10),
            label: "Login", revision: 1, author: .model
        )
        let h = Harness(events: [try createdEvent(node)])

        h.coordinator.islandHost.handle(inbound: .sketchSelection(ids: ["n1", "ghost"]))

        #expect(h.coordinator.selectedSketchIDs == ["n1", "ghost"])
        #expect(h.coordinator.selectedSketchNodes.map(\.id) == ["n1"])
        #expect(h.coordinator.sketchSelectionForPrompt == [SketchSelection(id: "n1", label: "Login")])
    }

    @Test("an empty sketch selection clears it")
    @MainActor
    func emptySketchSelectionClears() throws {
        let node = CanvasObject(
            id: "n1", kind: .node, frame: BoardRect(x: 0, y: 0, width: 10, height: 10),
            label: "Login", revision: 1, author: .model
        )
        let h = Harness(events: [try createdEvent(node)])
        h.coordinator.islandHost.handle(inbound: .sketchSelection(ids: ["n1"]))

        h.coordinator.islandHost.handle(inbound: .sketchSelection(ids: []))

        #expect(h.coordinator.selectedSketchIDs.isEmpty)
        #expect(h.coordinator.sketchSelectionForPrompt.isEmpty)
    }

    /// An unlabelled node still has to be nameable: the id is what the model
    /// is told to refer to it by anyway.
    @Test("a selected node with no label names itself by id")
    @MainActor
    func unlabelledSelectedNodeNamesItselfByID() throws {
        let node = CanvasObject(
            id: "n2", kind: .node, frame: BoardRect(x: 0, y: 0, width: 10, height: 10),
            revision: 1, author: .user
        )
        let h = Harness(events: [try createdEvent(node)])

        h.coordinator.islandHost.handle(inbound: .sketchSelection(ids: ["n2"]))

        #expect(h.coordinator.sketchSelectionForPrompt == [SketchSelection(id: "n2", label: "n2")])
    }

    /// Only nodes are nameable. An edge's id is not something the model can
    /// draw inside or extend, and a bound label shares its container's stamp,
    /// so a node plus its own text is still one node.
    @Test("edges and repeated ids are not named as selected nodes")
    @MainActor
    func onlyNodesAreNamed() throws {
        let node = CanvasObject(
            id: "n1", kind: .node, frame: BoardRect(x: 0, y: 0, width: 10, height: 10),
            label: "Login", revision: 1, author: .model
        )
        let edge = CanvasObject(
            id: "e3", kind: .edge, frame: .zero, revision: 1, author: .model,
            edge: CanvasObject.EdgePayload(from: "n1", to: "n1", edgeLabel: "calls")
        )
        let h = Harness(events: [try createdEvent(node), try createdEvent(edge)])

        // The node, an edge, and the node's bound text — which carries its
        // container's own stamp, so it arrives as a repeat of `n1`.
        h.coordinator.islandHost.handle(inbound: .sketchSelection(ids: ["n1", "e3", "n1"]))

        #expect(h.coordinator.selectedSketchNodes.map(\.id) == ["n1"])
        #expect(h.coordinator.sketchSelectionForPrompt
            == [SketchSelection(id: "n1", label: "Login")])
    }

    /// The per-turn prompt closure reads the selection from a nonisolated
    /// context, so the coordinator has to PUSH every change out the way it
    /// pushes the summary — this is the seam the registry mirror hangs on.
    @Test("every selection change notifies the owner, which is what keeps the registry mirror current")
    @MainActor
    func selectionChangesArePushed() throws {
        let node = CanvasObject(
            id: "n1", kind: .node, frame: BoardRect(x: 0, y: 0, width: 10, height: 10),
            label: "Login", revision: 1, author: .model
        )
        let h = Harness(events: [try createdEvent(node)])
        _ = h.coordinator.mintIsland(
            id: "answer-1", type: "openui", title: "Answer",
            document: IslandDocument(source: .authored(jobID: UUID(), model: "m")),
            parentIslandID: nil
        )
        let registry = CanvasCoordinatorRegistry()
        let boardID = h.boardID
        let coordinator = h.coordinator
        coordinator.onSelectionChanged = { [weak coordinator] in
            guard let coordinator else { return }
            registry.updateSelection(
                anchor: coordinator.selectedAnchor, text: coordinator.selectedText,
                sketch: coordinator.sketchSelectionForPrompt, for: boardID
            )
        }

        coordinator.host(for: "answer-1").handle(inbound: .selection(blockID: "p1", text: "why"))
        #expect(registry.islandSelection(for: boardID)?.anchor
            == IslandDocument.Anchor(islandID: "answer-1", block: "p1"))
        #expect(registry.islandSelection(for: boardID)?.text == "why")

        coordinator.islandHost.handle(inbound: .sketchSelection(ids: ["n1"]))
        #expect(registry.sketchSelection(for: boardID)
            == [SketchSelection(id: "n1", label: "Login")])

        coordinator.host(for: "answer-1").handle(inbound: .selection(blockID: nil, text: nil))
        coordinator.islandHost.handle(inbound: .sketchSelection(ids: []))
        #expect(registry.islandSelection(for: boardID) == nil)
        #expect(registry.sketchSelection(for: boardID).isEmpty)
    }

    @Test("adding an image journals bytes and survives reopen")
    @MainActor
    func imageImportPersists() throws {
        let h = Harness(events: [])
        h.journal.reset()
        let bytes = Data([0x49, 0x49, 0x2A, 0x00])

        let created = try h.coordinator.addImage(
            data: bytes, filename: "shot.tiff", size: BoardSize(width: 640, height: 480)
        )

        #expect(created.kind == .island)
        #expect(created.island?.islandType == NativeIslandCatalog.image.type)
        #expect(created.island?.imageData == bytes)
        #expect(created.island?.imageFilename == "shot.tiff")
        #expect(isCanvasCreated(h.journal.events.last!)?.objectID == created.id)

        let reopened = Harness(events: h.journal.events)
        #expect(reopened.coordinator.document[created.id]?.island?.imageData == bytes)
        #expect(reopened.coordinator.document[created.id]?.island?.imageFilename == "shot.tiff")
    }

    @Test("registering a preview journals create and update, survives reopen, and rejects bad URLs without a write")
    @MainActor
    func previewRegistrationPersistsByTaskIdentity() throws {
        let h = Harness(events: [])
        h.journal.reset()

        let created = try h.coordinator.registerPreview(
            url: "http://localhost:5173/", title: "Canvas", projectPath: "/work/canvas",
            taskID: "task-42", viewport: .desktop
        )
        #expect(created.id == "preview-task-42")
        #expect(h.coordinator.preview(forTaskID: "task-42")?.id == created.id)
        #expect(isCanvasCreated(h.journal.events.last!)?.objectID == created.id)

        let projectPreview = try h.coordinator.registerPreview(
            url: "http://localhost:5173/storybook", title: "Storybook", projectPath: "/work/story"
        )
        let reusedProjectPreview = try h.coordinator.registerPreview(
            url: "http://localhost:5173/storybook", title: "Storybook", projectPath: "/work/story"
        )
        let separateRoute = try h.coordinator.registerPreview(
            url: "http://localhost:5173/docs", title: "Docs", projectPath: "/work/story"
        )
        #expect(reusedProjectPreview.id == projectPreview.id)
        #expect(separateRoute.id != projectPreview.id)
        #expect(h.coordinator.preview(
            projectPath: "/work/story", url: URL(string: "http://localhost:5173/storybook")!
        )?.id == projectPreview.id)

        let updated = try h.coordinator.registerPreview(
            url: "http://localhost:5173/settings", title: "Canvas settings", projectPath: "/work/canvas",
            taskID: "task-42", viewport: .mobile
        )
        #expect(updated.id == created.id)
        #expect(h.coordinator.previewDescriptor(for: created.id)?.viewport == .mobile)
        #expect(isCanvasUpdated(h.journal.events.last!)?.objectID == created.id)

        let reopened = Harness(events: h.journal.events)
        #expect(reopened.coordinator.preview(forTaskID: "task-42")?.id == created.id)
        #expect(reopened.coordinator.previewDescriptor(for: created.id)?.url.absoluteString
            == "http://localhost:5173/settings")

        let before = h.coordinator.document[created.id]
        let eventCount = h.journal.events.count
        #expect(throws: (any Error).self) {
            try h.coordinator.registerPreview(
                url: "https://example.com:3000/", title: "Unsafe", taskID: "task-42"
            )
        }
        #expect(h.coordinator.document[created.id] == before)
        #expect(h.journal.events.count == eventCount)
    }
}

// MARK: - Whiteboard cues (VOI-229 S6)

/// A wait that ends only when a test opens it: the park window's sleep.
private final class SleepGate: @unchecked Sendable {
    private let lock = NSLock()
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if opened { lock.unlock(); continuation.resume(); return }
            waiters.append(continuation)
            lock.unlock()
        }
    }

    func open() {
        lock.lock()
        opened = true
        let ready = waiters
        waiters = []
        lock.unlock()
        ready.forEach { $0.resume() }
    }
}

/// What each park timer was asked to wait, and whether it was cancelled.
private final class ParkWaits: @unchecked Sendable {
    private let lock = NSLock()
    private var rows: [(Duration, Bool)] = []
    func add(_ duration: Duration, cancelled: Bool) { lock.lock(); rows.append((duration, cancelled)); lock.unlock() }
    var all: [(Duration, Bool)] { lock.lock(); defer { lock.unlock() }; return rows }
}

extension BoardCanvasCoordinatorTests {

    @MainActor
    private static func cueHarness(nodes: [String] = ["c", "d"]) -> Harness {
        let h = Harness(events: [])
        h.coordinator.islandHost.handle(inbound: .unknown(type: "ready", raw: Data()))
        if !nodes.isEmpty {
            _ = h.coordinator.applyModelWriteBatch(nodes.enumerated().map { index, id in
                Self.modelNode(id, x: Double(index) * 100)
            })
        }
        h.outbound.reset()
        return h
    }

    private static func modelNode(_ id: String, x: Double = 0) -> CanvasWrite {
        CanvasWrite(op: .create(CanvasObject(
            id: id, kind: .node, frame: BoardRect(x: x, y: 0, width: 10, height: 10),
            label: id.uppercased(), author: .model
        )), baseRevision: nil, author: .model)
    }

    private static func shows(_ messages: [IslandOutbound]) -> [IslandOutbound] {
        messages.filter { message in
            switch message { case .show, .showMany, .clearShow: true; default: false }
        }
    }

    @Test("a cue for a drawn element lights it with keep, and the reply's cues accumulate")
    @MainActor
    func cueLightsDrawnElementWithKeep() {
        let h = Self.cueHarness()
        let sketch = h.coordinator.sketchIslandID
        #expect(h.coordinator.showCue(Address(surface: sketch, part: "c")))
        #expect(h.coordinator.showCue(Address(surface: sketch, part: "d")))
        #expect(Self.shows(h.outbound.messages) == [
            .show(blockID: "c", emphasis: .highlight, keep: true),
            .show(blockID: "d", emphasis: .highlight, keep: true),
        ])
        #expect(h.coordinator.canvas.shownIslandID == sketch)
        #expect(h.coordinator.keptCueIDs == ["c", "d"])
        #expect(h.outbound.updateScenes.isEmpty, "a cue re-pushed the scene")
    }

    @Test("a new reply clears the kept glows once; nothing to clear sends nothing")
    @MainActor
    func newReplyClearsKeptGlows() {
        let h = Self.cueHarness()
        h.coordinator.showCue(Address(surface: h.coordinator.sketchIslandID, part: "c"))
        h.outbound.reset()
        h.coordinator.resetCues(.replyOpened)
        #expect(h.outbound.messages == [.clearShow])
        #expect(h.coordinator.keptCueIDs.isEmpty)
        h.coordinator.resetCues(.replyOpened)
        #expect(h.outbound.messages == [.clearShow])
    }

    @Test("a cue for an element not drawn yet waits; the write that draws it lights only the cued element")
    @MainActor
    func parkedCueLightsAtLanding() {
        let h = Self.cueHarness(nodes: [])
        let sketch = h.coordinator.sketchIslandID
        #expect(h.coordinator.showCue(Address(surface: sketch, part: "queue")))
        #expect(Self.shows(h.outbound.messages).isEmpty, "nothing to light yet")
        #expect(h.coordinator.parkedCueParts == ["queue"])

        _ = h.coordinator.applyModelWriteBatch([Self.modelNode("worker"), Self.modelNode("queue", x: 100)])
        #expect(h.outbound.updateScenes.count == 1)
        #expect(Self.shows(h.outbound.messages) == [.show(blockID: "queue", emphasis: .highlight, keep: true)],
                "the landing lit only the cued element, not everything drawn")
        #expect(h.coordinator.parkedCueParts.isEmpty)
        #expect(h.coordinator.keptCueIDs == ["queue"])
    }

    @Test("two parked cues landing in one write light together in one showMany")
    @MainActor
    func twoParkedCuesOneShowMany() {
        let h = Self.cueHarness(nodes: [])
        let sketch = h.coordinator.sketchIslandID
        h.coordinator.showCue(Address(surface: sketch, part: "a1"))
        h.coordinator.showCue(Address(surface: sketch, part: "b1"))
        _ = h.coordinator.applyModelWriteBatch([Self.modelNode("b1"), Self.modelNode("a1", x: 100)])
        #expect(Self.shows(h.outbound.messages) == [
            .showMany(blockIDs: ["a1", "b1"], emphasis: .highlight, keep: true),
        ])
    }

    @Test("a parked cue past its window is dropped, and the landing lights what changed, as before")
    @MainActor
    func expiredParkedCueIsDropped() async {
        let h = Self.cueHarness(nodes: [])
        let gate = SleepGate()
        h.coordinator.cueParkSleep = { _ in await gate.wait() }
        h.coordinator.showCue(Address(surface: h.coordinator.sketchIslandID, part: "queue"))
        gate.open()
        for _ in 0..<100 where !h.coordinator.parkedCueParts.isEmpty {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(h.coordinator.parkedCueParts.isEmpty)
        _ = h.coordinator.applyModelWriteBatch([Self.modelNode("worker"), Self.modelNode("queue", x: 100)])
        #expect(Self.shows(h.outbound.messages) == [.showMany(blockIDs: ["worker", "queue"], emphasis: .highlight)])
    }

    @Test("a barge-in drops parked cues and keeps the kept glows; the conversation's end clears them")
    @MainActor
    func bargeInDropsParkedCues() {
        let h = Self.cueHarness()
        let sketch = h.coordinator.sketchIslandID
        h.coordinator.showCue(Address(surface: sketch, part: "c"))
        h.coordinator.showCue(Address(surface: sketch, part: "queue"))
        h.outbound.reset()
        h.coordinator.resetCues(.bargeIn)
        #expect(h.coordinator.parkedCueParts.isEmpty)
        #expect(h.coordinator.keptCueIDs == ["c"], "a kept glow survives a barge-in")
        #expect(!h.outbound.messages.contains(.clearShow))
        _ = h.coordinator.applyModelWriteBatch([Self.modelNode("queue", x: 300)])
        #expect(Self.shows(h.outbound.messages) == [.show(blockID: "queue", emphasis: .none, keep: true)],
                "scrolled to as a drawing, not lit as a cue, and the kept glow stays")
        h.outbound.reset()
        h.coordinator.resetCues(.conversationEnded)
        #expect(h.outbound.messages == [.clearShow])
        #expect(h.coordinator.keptCueIDs.isEmpty)
    }

    @Test("the park window is 8 s, and a reset or a landing stops its timer")
    @MainActor
    func parkTimerStops() async {
        #expect(BoardCanvasCoordinator.cueParkWindow == .seconds(8))
        let h = Self.cueHarness(nodes: [])
        let gate = SleepGate()
        let waits = ParkWaits()
        h.coordinator.cueParkSleep = { duration in
            await gate.wait()
            waits.add(duration, cancelled: Task.isCancelled)
        }
        let sketch = h.coordinator.sketchIslandID
        h.coordinator.showCue(Address(surface: sketch, part: "queue"))
        h.coordinator.showCue(Address(surface: sketch, part: "worker"))
        h.coordinator.resetCues(.bargeIn)
        h.coordinator.showCue(Address(surface: sketch, part: "late"))
        _ = h.coordinator.applyModelWriteBatch([Self.modelNode("late")])
        gate.open()
        for _ in 0..<100 where waits.all.count < 3 { try? await Task.sleep(for: .milliseconds(10)) }
        #expect(waits.all.map(\.0) == [.seconds(8), .seconds(8), .seconds(8)])
        #expect(waits.all.allSatisfy { $0.1 }, "every timer was cancelled: two by the reset, one by the landing")
    }

    @Test("a reloaded whiteboard page holds no glows: the kept cue ids are cleared")
    @MainActor
    func pageReloadClearsKeptCues() {
        let h = Self.cueHarness()
        h.coordinator.showCue(Address(surface: h.coordinator.sketchIslandID, part: "c"))
        h.coordinator.islandHost.reset()
        h.coordinator.islandHost.handle(inbound: .unknown(type: "ready", raw: Data()))
        #expect(h.coordinator.keptCueIDs.isEmpty)
        h.outbound.reset()
        _ = h.coordinator.applyModelWriteBatch([Self.modelNode("e", x: 300)])
        #expect(Self.shows(h.outbound.messages) == [.show(blockID: "e", emphasis: .highlight)],
                "nothing kept any more, so the landing lights what changed")
    }

    @Test("hiding the whiteboard clears its selection in the mirror; a write that changed nothing keeps what was lit")
    @MainActor
    func mirrorFollowsReconcileAndLanding() {
        let h = Self.cueHarness()
        h.coordinator.islandHost.handle(inbound: .sketchSelection(ids: ["d"]))
        #expect(h.coordinator.contextMirror.cueTable(anchor: nil, whiteboardTurn: true)?.rows.first?.key == "d")
        _ = h.coordinator.setMinimized(islandID: h.coordinator.sketchIslandID, true)
        #expect(h.coordinator.contextMirror.cueTable(anchor: nil, whiteboardTurn: true)?.rows.first?.key == "c",
                "the cleared selection no longer leads")

        _ = h.coordinator.setMinimized(islandID: h.coordinator.sketchIslandID, false)
        _ = h.coordinator.applyModelWriteBatch([Self.modelNode("e", x: 300)])
        _ = h.coordinator.applyModelWriteBatch([
            CanvasWrite(op: .delete(id: "d"), baseRevision: nil, author: .model),
        ])
        #expect(h.coordinator.contextMirror.cueTable(anchor: nil, whiteboardTurn: true)?.rows.first?.key == "e",
                "a delete lights nothing, so the last drawing still leads")
    }

    @Test("while the reply's cues are kept, a landing with no cue for it lights nothing")
    @MainActor
    func keptCuesAreNotWipedByALanding() {
        let h = Self.cueHarness()
        h.coordinator.showCue(Address(surface: h.coordinator.sketchIslandID, part: "c"))
        h.outbound.reset()
        _ = h.coordinator.applyModelWriteBatch([Self.modelNode("e", x: 300)])
        #expect(h.outbound.updateScenes.count == 1)
        #expect(Self.shows(h.outbound.messages) == [.show(blockID: "e", emphasis: .none, keep: true)],
                "the new drawing is scrolled to without a glow; a show without keep would wipe the kept cue")
        h.outbound.reset()
        _ = h.coordinator.applyModelWriteBatch([Self.modelNode("f", x: 400), Self.modelNode("g", x: 500)])
        #expect(Self.shows(h.outbound.messages) == [.showMany(blockIDs: ["f", "g"], emphasis: .none, keep: true)])
        #expect(h.coordinator.keptCueIDs == ["c"], "a scroll-only show keeps nothing")
    }

    @Test("a cue on another surface is the canvas show unchanged; a surface not on the board is refused")
    @MainActor
    func otherSurfacesUnchanged() {
        let h = Self.cueHarness()
        #expect(!h.coordinator.showCue(Address(surface: "nowhere", part: "x")))
        #expect(h.coordinator.showCue(Address(surface: h.coordinator.sketchIslandID)))
        #expect(Self.shows(h.outbound.messages).isEmpty, "a whole-surface cue marks no element")
        #expect(h.coordinator.parkedCueParts.isEmpty)
    }

    @Test("the sketch selection and what Canvas drew reach the mirror's whiteboard table")
    @MainActor
    func selectionAndLitReachTheMirror() {
        let h = Self.cueHarness()
        #expect(h.coordinator.contextMirror.cueTable(anchor: nil, whiteboardTurn: true)?.rows.map(\.key) == ["c", "d"])
        _ = h.coordinator.applyModelWriteBatch([Self.modelNode("e", x: 300)])
        #expect(h.coordinator.contextMirror.cueTable(anchor: nil, whiteboardTurn: true)?.rows.first?.key == "e")
        h.coordinator.islandHost.handle(inbound: .sketchSelection(ids: ["d"]))
        #expect(h.coordinator.contextMirror.cueTable(anchor: nil, whiteboardTurn: true)?.rows.prefix(2)
            .map(\.key) == ["d", "e"])
    }

    @Test("the fire seam lights a whiteboard element with keep")
    @MainActor
    func registryFiringUsesShowCue() {
        let h = Self.cueHarness()
        let registry = CanvasCoordinatorRegistry()
        registry.register(h.coordinator, for: h.boardID)
        #expect(RegistryCueFiring.fire(Address(surface: h.coordinator.sketchIslandID, part: "c"),
                                       registry: registry, boardID: h.boardID, activeBoardID: h.boardID))
        #expect(Self.shows(h.outbound.messages) == [.show(blockID: "c", emphasis: .highlight, keep: true)])
    }
}
