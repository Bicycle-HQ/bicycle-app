import CoreGraphics
import Foundation
import Testing
@testable import Base
@testable import Compose

// Wave 6 (VOI-232), Task 12: the one streaming island writer that the
// author and the working-island driver share. The writer owns the 0.25 s
// throttle, the at-most-one trailing push, the dirty flag and the
// first-content trigger; what a stream accumulates is its source's.

// MARK: - Fakes

@MainActor
private final class PushSurface: IslandSurface {
    private(set) var pushes: [(text: String, journal: Bool)] = []
    private var objects: [String: CanvasObject] = [:]

    init(island: String) {
        objects[island] = CanvasObject(
            id: island, kind: .island, frame: .zero, label: island, author: .model,
            island: CanvasObject.IslandPayload(minimized: false, islandType: "openui",
                                               document: IslandDocument(text: "", source: .authored(jobID: UUID(), model: "m"))))
    }

    var document: CanvasDocument { CanvasDocument(objects: objects) }
    var islandInViewID: String? { nil }
    var selectedAnchor: IslandDocument.Anchor? { nil }
    func mintIsland(id: String, type: String, title: String, document: IslandDocument?,
                    parentIslandID: String?, size: BoardSize?, cause: String) -> ApplyResult { .applied(newRevision: 1) }
    func updateDocument(islandID: String, journal: Bool, title: String?,
                        _ mutate: (inout IslandDocument) -> Void) -> ApplyResult {
        guard var object = objects[islandID], var doc = object.island?.document else { return .applied(newRevision: -1) }
        mutate(&doc)
        object.island?.document = doc
        objects[islandID] = object
        pushes.append((doc.text, journal))
        return .applied(newRevision: doc.revision)
    }
    func removeIsland(islandID: String) -> ApplyResult { .applied(newRevision: -1) }
    func setMinimized(islandID: String, _ minimized: Bool) -> ApplyResult { .applied(newRevision: 1) }
    func addConversationEdge(from: String, to: String, label: String) -> ApplyResult { .applied(newRevision: 1) }
    func show(_ address: Address, takeCamera: Bool) {}
    func parentForNewWorkingIsland(clickedIslandID: String?)
        -> (parent: String?, rule: IslandParentRule) { (nil, .none) }
    func clearSelection(in islandID: String) {}
    func applyModelWriteBatch(_ writes: [CanvasWrite], focus: [String]?) -> BatchResult { .applied([]) }
    func voiceTurnWrote(_ islandID: String) {}
    func islandAmended(_ islandID: String, changed: [String]) {}
    func tearDownIslandHosts() -> Int { 0 }
}

@MainActor
private final class PushSurfaces: BoardSurfaces {
    let board = UUID()
    let surface: PushSurface
    init(island: String) { surface = PushSurface(island: island) }
    func surface(for boardID: UUID) -> (any IslandSurface)? { boardID == board ? surface : nil }
    func unregister(_ boardID: UUID) {}
}

@MainActor
private final class Timers {
    private(set) var pending: [(delay: TimeInterval, action: @MainActor () -> Void)] = []
    func schedule(_ delay: TimeInterval, _ action: @escaping @MainActor () -> Void) {
        pending.append((delay, action))
    }
    func fire() {
        let actions = pending
        pending.removeAll()
        for entry in actions { entry.action() }
    }
}

@MainActor
private final class Clock {
    private(set) var now = Date(timeIntervalSince1970: 4_000_000_000)
    func advance(_ seconds: TimeInterval) { now = now.addingTimeInterval(seconds) }
}

/// The plainest source: the text so far.
private struct TextSource: IslandDocumentSource {
    var text = ""
    mutating func ingest(_ input: String) { text += input }
    func render() -> String { text }
}

@MainActor
private struct Rig {
    let surfaces = PushSurfaces(island: "island-1")
    let timers = Timers()
    let clock = Clock()
    var pushed: [String] { surfaces.surface.pushes.map(\.text) }

    func writer(showing: Bool = true,
                onPushed: @escaping @MainActor (String) -> Void = { _ in },
                firstContent: StreamingIslandWriter<TextSource>.FirstContent? = nil) -> StreamingIslandWriter<TextSource> {
        StreamingIslandWriter(
            board: surfaces.board, island: "island-1", source: TextSource(), surfaces: surfaces,
            showing: showing, clock: { [clock] in clock.now }, scheduler: timers.schedule,
            onPushed: onPushed, firstContent: firstContent
        )
    }
}

@Suite("StreamingIslandWriter (VOI-232)")
@MainActor
struct StreamingIslandWriterTests {

    @Test("the push interval is a quarter second, and both writers' public constants agree")
    func pushInterval() {
        #expect(StreamingIslandWriter<TextSource>.pushInterval == 0.25)
        #expect(AuthoringCoordinator.pushInterval == 0.25)
        #expect(WorkingIslandDriver.pushInterval == 0.25)
    }

    @Test("the first ingest pushes immediately, unjournaled, and arms no timer")
    func firstIngestPushesNow() {
        let rig = Rig()
        var announced: [String] = []
        let writer = rig.writer(onPushed: { announced.append($0) })
        writer.ingest("a")
        #expect(rig.pushed == ["a"])
        #expect(rig.surfaces.surface.pushes.map(\.journal) == [false])
        #expect(announced == ["a"])
        #expect(rig.timers.pending.isEmpty)
        #expect(!writer.isDirty)
    }

    @Test("five ingests within 0.25 s after a push produce exactly one trailing push carrying the last content")
    func fiveIngestsOneTrailingPush() {
        let rig = Rig()
        let writer = rig.writer()
        writer.ingest("0")
        for chunk in ["1", "2", "3", "4", "5"] {
            rig.clock.advance(0.04)
            writer.ingest(chunk)
        }
        #expect(rig.pushed == ["0"], "nothing past the first push lands inside the interval")
        #expect(rig.timers.pending.count == 1, "at most one trailing push in flight")
        #expect(abs((rig.timers.pending.first?.delay ?? 0) - (0.25 - 0.04)) < 1e-6,
                "the trailing push waits out the rest of the interval from the first late ingest")
        rig.clock.advance(0.1)
        rig.timers.fire()
        #expect(rig.pushed == ["0", "012345"])
        #expect(rig.timers.pending.isEmpty)
    }

    @Test("a trailing push that finds nothing new pushes nothing")
    func trailingPushWhenCleanIsANoOp() {
        let rig = Rig()
        let writer = rig.writer()
        writer.ingest("a")
        rig.clock.advance(0.1)
        writer.ingest("b")
        writer.flush()
        #expect(rig.pushed == ["a", "ab"])
        rig.timers.fire()
        #expect(rig.pushed == ["a", "ab"], "flush cleared the dirty flag, so the armed timer has nothing to do")
    }

    @Test("a flush after a pushed, clean state is a no-op; a dirty flush pushes without announcing")
    func flush() {
        let rig = Rig()
        var announced = 0
        let writer = rig.writer(onPushed: { _ in announced += 1 })
        writer.ingest("a")
        writer.flush()
        #expect(rig.pushed == ["a"])
        rig.clock.advance(0.05)
        writer.ingest("b")
        writer.flush()
        #expect(rig.pushed == ["a", "ab"])
        #expect(announced == 1, "a flush is the quiet push a finishing run makes, with no push trace")
    }

    @Test("a writer that is not showing accumulates, schedules nothing and pushes nothing")
    func silentAccumulates() {
        let rig = Rig()
        let writer = rig.writer(showing: false)
        writer.ingest("a")
        writer.ingest("b")
        writer.flush()
        #expect(rig.pushed.isEmpty)
        #expect(rig.timers.pending.isEmpty)
        #expect(writer.source.text == "ab")
    }

    @Test("silencing a showing writer empties what it was told to and lets an armed timer land on nothing")
    func silenceMidStream() {
        let rig = Rig()
        let writer = rig.writer()
        writer.ingest("a")
        writer.ingest("b")
        writer.silence { $0.text = "" }
        writer.ingest("c")
        rig.clock.advance(1)
        rig.timers.fire()
        #expect(rig.pushed == ["a"])
        #expect(writer.source.text == "c")
    }

    @Test("a closed writer's armed timer pushes nothing")
    func closedWriterIsInert() {
        let rig = Rig()
        let writer = rig.writer()
        writer.ingest("a")
        writer.ingest("b")
        writer.close()
        rig.clock.advance(1)
        rig.timers.fire()
        writer.ingest("c")
        writer.flush()
        #expect(rig.pushed == ["a"])
    }

    @Test("update marks dirty without pushing; pushSoon applies the throttle")
    func updateThenPushSoon() {
        let rig = Rig()
        let writer = rig.writer()
        writer.update { $0.text = "x" }
        #expect(writer.isDirty)
        #expect(rig.pushed.isEmpty)
        writer.pushSoon()
        #expect(rig.pushed == ["x"])
    }

    @Test("first content fires once, on the first push whose source is ready, with the pushed text")
    func firstContentFiresOnce() {
        let rig = Rig()
        var fired: [String] = []
        let writer = rig.writer(firstContent: .init(isReady: { $0.text.contains("!") }, fire: { fired.append($0) }))
        writer.ingest("a")
        #expect(fired.isEmpty)
        rig.clock.advance(0.3)
        writer.ingest("!")
        rig.clock.advance(0.3)
        writer.ingest("b")
        #expect(fired == ["a!"])
    }

    @Test("an authored source writing into a handed-over island keeps the fold's statements on every push")
    func handoverFoldKeepsItsStatements() {
        let fold = (statements: [
            #"w_fold = Disclosure("How I explored it", [w_c1])"#,
            #"w_c1 = TimelineStep("w_c1", "Reading LookupRunner.swift", "Read", "done", "", "now")"#,
        ], rootID: "w_fold")
        let surfaces = PushSurfaces(island: "working-1")
        let timers = Timers()
        let clock = Clock()
        let writer = StreamingIslandWriter(
            board: surfaces.board, island: "working-1",
            source: AuthoredTextSource(fold: fold, video: { nil }), surfaces: surfaces,
            showing: true, clock: { clock.now }, scheduler: timers.schedule
        )
        writer.ingest("root = Card([h])\n")
        clock.advance(0.3)
        writer.ingest("h = CardHeader(\"The fork\", \"\")\n")
        #expect(surfaces.surface.pushes.count == 2)
        for push in surfaces.surface.pushes {
            for statement in fold.statements {
                #expect(push.text.contains(statement))
            }
            #expect(push.text.hasPrefix("root = Card([w_fold, h])"))
        }
        #expect(writer.source.buffer == "root = Card([h])\nh = CardHeader(\"The fork\", \"\")\n")
    }

    @Test("an agent source renders its builder and hands back what the builder ingested")
    func agentSource() {
        let surfaces = PushSurfaces(island: "working-1")
        let clock = Clock()
        let writer = StreamingIslandWriter(
            board: surfaces.board, island: "working-1",
            source: AgentRunSource(builder: WorkingDocumentBuilder(title: "Working: x")), surfaces: surfaces,
            showing: true, clock: { clock.now }, scheduler: Timers().schedule
        )
        let fact = writer.ingest(.init(event: AgentStreamEvent(kind: .text(text: "Found it.")), at: clock.now))
        #expect(fact != nil)
        #expect(surfaces.surface.pushes.map(\.text) == [writer.source.builder.render()])
    }
}
