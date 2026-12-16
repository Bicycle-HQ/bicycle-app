import CoreGraphics
import Foundation
import Synchronization
import Testing
@testable import Base
@testable import Compose

// Wave 6 (VOI-232), Task 12: golden replays of the two streaming island
// writers, recorded from `AuthoringCoordinator` and `WorkingIslandDriver`
// BEFORE they shared `StreamingIslandWriter`.
//
// Each scenario drives a fixed script of chunks / agent events, clock moves
// and timer firings through a recording `IslandSurface`, and writes one log
// line per thing a person could see or a trace reader could read: every
// document pushed (journaled or not, with its full text and the clock time),
// every mint, edge, show, minimize and removal, every timer armed (with its
// delay) and fired, every first-content hook, and every trace line. The
// expected logs below are what today's code produced. A refactor that moves
// one push, reorders one timer, or changes one byte of one document fails
// here.

// MARK: - Recording harness

/// One ordered log for the whole scenario. A `Mutex` because the trace
/// closures are `@Sendable`; every writer is on the main actor anyway.
private final class GoldenLog: Sendable {
    private let lines = Mutex<[String]>([])
    func add(_ line: String) { lines.withLock { $0.append(line) } }
    var collected: [String] { lines.withLock { $0 } }

    /// Job and run ids are minted inside the code under test, so each UUID
    /// is replaced by a stable token in order of first appearance.
    var normalized: [String] {
        let pattern = try! NSRegularExpression(
            pattern: "[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}")
        var tokens: [String: String] = [:]
        return collected.map { line in
            var out = line
            let ns = line as NSString
            for match in pattern.matches(in: line, range: NSRange(location: 0, length: ns.length)).reversed() {
                let found = ns.substring(with: match.range).lowercased()
                let token = tokens[found] ?? "<id\(tokens.count + 1)>"
                tokens[found] = token
                out = (out as NSString).replacingCharacters(in: match.range, with: token)
            }
            return out
        }
    }
}

@MainActor
private final class GoldenClock {
    /// Far in the future, so `WorkingDocumentBuilder.render()`'s wall-clock
    /// `now` is always before every row and every row reads "now".
    static let origin = Date(timeIntervalSince1970: 4_000_000_000)
    private(set) var now = GoldenClock.origin
    func advance(_ seconds: TimeInterval) { now = now.addingTimeInterval(seconds) }
    var t: String { String(format: "%.3f", now.timeIntervalSince(Self.origin)) }
}

/// FIFO, like the hand-driven schedulers in the driver and author suites.
@MainActor
private final class GoldenScheduler {
    let log: GoldenLog
    let clock: GoldenClock
    private var pending: [@MainActor () -> Void] = []
    init(log: GoldenLog, clock: GoldenClock) { self.log = log; self.clock = clock }

    func schedule(_ delay: TimeInterval, _ action: @escaping @MainActor () -> Void) {
        log.add("t=\(clock.t) schedule delay=\(String(format: "%.3f", delay))")
        pending.append(action)
    }

    func fire() {
        let actions = pending
        pending.removeAll()
        log.add("t=\(clock.t) fire \(actions.count)")
        for action in actions { action() }
    }
}

@MainActor
private final class RecordingSurface: IslandSurface {
    let log: GoldenLog
    let clock: GoldenClock
    private var objects: [String: CanvasObject] = [:]
    init(log: GoldenLog, clock: GoldenClock) { self.log = log; self.clock = clock }

    var document: CanvasDocument { CanvasDocument(objects: objects) }
    var islandInViewID: String? { nil }
    var selectedAnchor: IslandDocument.Anchor? { nil }

    /// Puts an island on the board without logging it — a scenario's setup.
    func seed(id: String, document: IslandDocument) {
        objects[id] = CanvasObject(
            id: id, kind: .island, frame: .zero, label: id, author: .model,
            island: CanvasObject.IslandPayload(minimized: false, islandType: "openui", document: document))
    }

    func mintIsland(id: String, type: String, title: String, document: IslandDocument?,
                    parentIslandID: String?, size: BoardSize?, cause: String) -> ApplyResult {
        log.add("t=\(clock.t) mint id=\(id) type=\(type) title=\(title.debugDescription)"
                + " parent=\(parentIslandID ?? "nil") cause=\(cause)"
                + " text=\((document?.text ?? "").debugDescription)")
        objects[id] = CanvasObject(
            id: id, kind: .island, frame: .zero, label: title, author: .model,
            island: CanvasObject.IslandPayload(minimized: false, islandType: type, document: document))
        return .applied(newRevision: 1)
    }

    func updateDocument(islandID: String, journal: Bool, title: String?,
                        _ mutate: (inout IslandDocument) -> Void) -> ApplyResult {
        guard var object = objects[islandID], var doc = object.island?.document else {
            log.add("t=\(clock.t) update id=\(islandID) MISSING")
            return .applied(newRevision: -1)
        }
        mutate(&doc)
        if journal { doc.revision += 1 }
        object.island?.document = doc
        if let title { object.label = title }
        objects[islandID] = object
        log.add("t=\(clock.t) update id=\(islandID) journal=\(journal) title=\(title.debugDescription)"
                + " status=\(doc.status) spoken=\(doc.spoken.debugDescription) rev=\(doc.revision)"
                + " text=\(doc.text.debugDescription)")
        return .applied(newRevision: doc.revision)
    }

    func removeIsland(islandID: String) -> ApplyResult {
        log.add("t=\(clock.t) remove id=\(islandID)")
        objects[islandID] = nil
        return .applied(newRevision: -1)
    }

    func setMinimized(islandID: String, _ minimized: Bool) -> ApplyResult {
        log.add("t=\(clock.t) minimize id=\(islandID) \(minimized)")
        return .applied(newRevision: 1)
    }

    func addConversationEdge(from: String, to: String, label: String) -> ApplyResult {
        log.add("t=\(clock.t) edge from=\(from) to=\(to) label=\(label.debugDescription)")
        return .applied(newRevision: 1)
    }

    func show(_ address: Address, takeCamera: Bool) {
        log.add("t=\(clock.t) show \(address.surface) part=\(address.part ?? "nil") takeCamera=\(takeCamera)")
    }

    func parentForNewWorkingIsland(clickedIslandID: String?)
        -> (parent: String?, rule: IslandParentRule) {
        (clickedIslandID, clickedIslandID == nil ? .none : .click)
    }

    func clearSelection(in islandID: String) {}
    func applyModelWriteBatch(_ writes: [CanvasWrite], focus: [String]?) -> BatchResult { .applied([]) }
    func voiceTurnWrote(_ islandID: String) { log.add("t=\(clock.t) voiceTurnWrote \(islandID)") }
    func islandAmended(_ islandID: String, changed: [String]) {
        log.add("t=\(clock.t) amended \(islandID) changed=\(changed)")
    }
    func tearDownIslandHosts() -> Int { 0 }
}

@MainActor
private final class RecordingSurfaces: BoardSurfaces {
    let board: UUID
    let surface: RecordingSurface
    init(board: UUID, surface: RecordingSurface) { self.board = board; self.surface = surface }
    func surface(for boardID: UUID) -> (any IslandSurface)? { boardID == board ? surface : nil }
    func unregister(_ boardID: UUID) {}
}

/// One scenario's world: a board, its recording surface, a clock, a FIFO
/// scheduler and the shared log.
@MainActor
private struct World {
    let board = UUID(uuidString: "00000000-0000-0000-0000-0000000000B0")!
    let log = GoldenLog()
    let clock = GoldenClock()
    let scheduler: GoldenScheduler
    let surfaces: RecordingSurfaces
    init() {
        scheduler = GoldenScheduler(log: log, clock: clock)
        surfaces = RecordingSurfaces(board: board, surface: RecordingSurface(log: log, clock: clock))
    }

    func author(runner: @escaping AuthoringCoordinator.Runner) -> AuthoringCoordinator {
        let subject = AuthoringCoordinator(
            registry: surfaces, credential: { VoiceCredential(kind: .chatGPTSubscription, token: "") },
            systemPrompt: "SYSTEM", model: { "claude-sonnet-5" }, enabled: { true },
            runner: runner, clock: { [clock] in clock.now }, scheduler: scheduler.schedule
        )
        let log = self.log
        subject.trace = { log.add("trace \($0)") }
        return subject
    }

    func driver(authoring: Bool) -> WorkingIslandDriver {
        let log = self.log
        return WorkingIslandDriver(
            registry: surfaces, authoringEnabled: { authoring },
            clock: { [clock] in clock.now }, scheduler: scheduler.schedule,
            trace: { log.add("trace \($0)") }
        )
    }
}

/// One step of a scripted model call: a chunk handed to `onChunk`, or a
/// main-actor action (move the clock, fire the timers) run once every chunk
/// before it has been ingested.
private enum Step: Sendable {
    case chunk(String)
    case main(@MainActor @Sendable () -> Void)
}

/// Lets the main-actor ingest hops enqueued by `onChunk` run before the
/// script goes on. They are FIFO on the main queue, and the yields are a
/// second guarantee rather than the first.
private func settle() async {
    for _ in 0..<4 { await Task.yield() }
    await MainActor.run {}
    for _ in 0..<4 { await Task.yield() }
}

/// A runner that plays one script per call (pass 1, pass 2, …) and returns
/// that pass's result.
private func scriptedRunner(
    _ passes: [[Step]], results: [Result<AuthoringRunner.Outcome, AuthoringRunner.Failure>]
) -> AuthoringCoordinator.Runner {
    let calls = Mutex(0)
    return { _, _, _, onChunk in
        let pass = calls.withLock { count in
            defer { count += 1 }
            return count
        }
        for step in passes[pass] {
            switch step {
            case let .chunk(text):
                onChunk(text)
                await settle()
            case let .main(action):
                await settle()
                await MainActor.run { action() }
            }
        }
        await settle()
        return results[pass]
    }
}

private func outcome(_ text: String, spoken: String) -> Result<AuthoringRunner.Outcome, AuthoringRunner.Failure> {
    .success(AuthoringRunner.Outcome(text: text, spoken: spoken, stopReason: "end_turn"))
}

private func lines(_ text: String) -> [Step] {
    text.components(separatedBy: "\n").map { .chunk($0 + "\n") }
}

/// Compares, and on a mismatch prints the whole recorded log as a Swift
/// array literal so the golden can be re-read line by line.
private func expectGolden(_ actual: [String], _ golden: [String], _ name: String,
                          sourceLocation: SourceLocation = #_sourceLocation) {
    if actual != golden {
        let literal = actual.map { "    " + $0.debugDescription + "," }.joined(separator: "\n")
        print("GOLDEN \(name) BEGIN\n\(literal)\nGOLDEN \(name) END")
        let firstDiff = zip(actual, golden).enumerated().first { $0.element.0 != $0.element.1 }
        Issue.record("""
            \(name): recorded log differs from the golden (actual \(actual.count) lines, golden \(golden.count)).
            first difference at line \(firstDiff?.offset ?? min(actual.count, golden.count)):
              actual: \(firstDiff?.element.0 ?? (actual.count > golden.count ? actual[golden.count] : "<end>"))
              golden: \(firstDiff?.element.1 ?? (golden.count > actual.count ? golden[actual.count] : "<end>"))
            """, sourceLocation: sourceLocation)
    }
}

// MARK: - Fixtures

private let cardText = """
root = Card([h, p])
h = CardHeader("Cold start", "Why it is slow")
p = Prose("The model loads on first use.")
"""

private let previousDocument = """
root = Card([h, s1, s2])
h = CardHeader("Cold start", "Why the suite is slow")
s1 = SectionItem("s1", "What happens", [b1])
b1 = Prose("The model loads on first use.")
s2 = SectionItem("s2", "The parser suite", [b2])
b2 = Prose("It compiles every file.")
"""

private let amendedDocument = """
root = Card([h, s1, s2, ans])
h = CardHeader("Cold start", "Why the suite is slow")
s1 = SectionItem("s1", "What happens", [b1])
b1 = Prose("The model loads on first use.")
s2 = SectionItem("s2", "The parser suite", [b2])
b2 = Prose("It compiles every file.")
ans = SectionItem("ans", "Why ninety seconds", [ansBody])
ansBody = Prose("The suite recompiles all 159 test files.")
"""

@Suite("Streaming island golden replays (VOI-232)")
@MainActor
struct StreamingIslandGoldenReplayTests {

    /// A minted look-up answer with a first-content hook: the first chunk
    /// pushes at once, chunks inside an interval ride one trailing push, the
    /// first rendered block shows the island and fires the hook, and the
    /// landing journals once.
    @Test("authored island: minted look-up, throttled pushes, first block, landing")
    func authoredMintedLookup() async throws {
        let world = World()
        let clock = world.clock, scheduler = world.scheduler, log = world.log
        let subject = world.author(runner: scriptedRunner([[
            .chunk("root = Card([h, p])\n"),
            .chunk("h = CardHeader(\"Cold start\", \"Why it is slow\")\n"),
            .main { clock.advance(0.1) },
            .chunk("p = Prose(\"The model"),
            .main { clock.advance(0.05) },
            .chunk(" loads on first use.\")\n"),
            .main { clock.advance(0.1); scheduler.fire() },
            .chunk("SPOKEN: The"),
            .main { clock.advance(0.3) },
            .chunk(" explanation is on the canvas."),
            .main { scheduler.fire() },
            .main { clock.advance(0.1) },
        ]], results: [outcome(cardText, spoken: "The explanation is on the canvas.")]))

        let started = subject.author(
            boardID: world.board, source: .lookup(brief: "why is cold start slow?", detail: "d", facts: "[]", terms: []),
            title: "Cold start", parentIslandID: "parent-1", anchor: nil,
            onFirstContent: { job in log.add("t=\(clock.t) hook first content \(job.islandID)") }
        )
        let job = try #require(started)
        await subject.wait(for: job.id)
        scheduler.fire()

        expectGolden(log.normalized, Self.authoredMintedLookupGolden, "authoredMintedLookup")
    }

    /// The handover: a working island streams the agent's events (with the
    /// one-second tick and the overdue-call timer on the same scheduler),
    /// folds its timeline when the run is answered, and the author writes
    /// into that island with the fold above every push and the landing.
    @Test("agent island hands over its fold, and the authored answer keeps the fold's statements")
    func agentHandoverThenAuthoredInto() async throws {
        let world = World()
        let clock = world.clock, scheduler = world.scheduler, log = world.log
        let driver = world.driver(authoring: true)
        let run = WorkRun(
            id: UUID(), brief: "how does the lookup lane fork?", cwd: "/repo", parentSessionID: nil,
            verb: .claude, scope: .board(id: world.board, sessionID: "sess-1"), startedAt: Date(),
            state: .running, finishedAt: nil
        )
        driver.runStarted(run)
        driver.event(run, AgentStreamEvent(kind: .toolUse(
            id: "1", name: "Read", inputJSON: #"{"file_path":"/x/LookupRunner.swift"}"#)))
        clock.advance(0.1)
        driver.event(run, AgentStreamEvent(kind: .text(text: "Two files, both in the lookup lane.")))
        clock.advance(0.05)
        driver.event(run, AgentStreamEvent(kind: .toolResult(toolUseID: "1", text: "ok", isError: false)))
        clock.advance(0.1)
        scheduler.fire()
        driver.event(run, AgentStreamEvent(kind: .toolUse(id: "2", name: "Grep", inputJSON: #"{"pattern":"fork"}"#)))
        clock.advance(1)
        scheduler.fire()
        clock.advance(0.01)
        driver.event(run, AgentStreamEvent(kind: .toolResult(toolUseID: "2", text: "3 matches", isError: false)))
        clock.advance(46)
        driver.runFinished(run, spoken: "it forks at the router", failure: nil, authorFollows: true)
        let handover = try #require(driver.takeHandover(for: run.id))
        log.add("handover island=\(handover.islandID) steps=\(handover.steps) root=\(handover.foldRootID)"
                + " statements=\(handover.foldStatements.count)")

        let subject = world.author(runner: scriptedRunner([[
            .chunk("root = Card([h, p])\n"),
            .main { clock.advance(0.1) },
            .chunk("h = CardHeader(\"The fork\", \"Where the lane splits\")\n"),
            .chunk("p = Prose(\"At the router.\")\n"),
            .main { clock.advance(0.2); scheduler.fire() },
            .chunk("SPOKEN: It forks at the router."),
        ]], results: [outcome("""
            root = Card([h, p])
            h = CardHeader("The fork", "Where the lane splits")
            p = Prose("At the router.")
            """, spoken: "It forks at the router.")]))
        let job = try #require(subject.author(
            boardID: world.board, source: .lookup(brief: run.brief, detail: "d", facts: "[]", terms: []),
            title: "The fork", parentIslandID: nil, anchor: nil,
            into: handover.islandID, fold: (statements: handover.foldStatements, rootID: handover.foldRootID)
        ))
        await subject.wait(for: job.id)
        scheduler.fire()

        let landed = try #require(world.surfaces.surface.document[handover.islandID]?.island?.document?.text)
        for statement in handover.foldStatements {
            #expect(landed.contains(statement), "the landed answer lost a fold statement: \(statement)")
        }
        expectGolden(log.normalized, Self.agentHandoverGolden, "agentHandoverThenAuthoredInto")
    }

    /// A working island with authoring off: throttled pushes, the tick, an
    /// overdue call reported after the minute, and the collapse.
    @Test("agent island: throttle, tick, overdue call, collapse")
    func agentCollapse() async throws {
        let world = World()
        let clock = world.clock, scheduler = world.scheduler
        let driver = world.driver(authoring: false)
        let run = WorkRun(
            id: UUID(), brief: "why is the build slow?", cwd: "/repo", parentSessionID: nil,
            verb: .claude, scope: .board(id: world.board, sessionID: "sess-1"), startedAt: Date(),
            state: .running, finishedAt: nil, originIslandID: "clicked-1"
        )
        driver.runStarted(run)
        driver.event(run, AgentStreamEvent(kind: .thinking(text: "Look at the build log first.")))
        driver.event(run, AgentStreamEvent(kind: .toolUse(id: "b1", name: "Bash", inputJSON: #"{"command":"swift build"}"#)))
        clock.advance(0.05)
        driver.event(run, AgentStreamEvent(kind: .text(text: "Building.")))
        clock.advance(0.3)
        scheduler.fire()
        clock.advance(0.1)
        driver.event(run, AgentStreamEvent(kind: .text(text: "Still building.")))
        clock.advance(61)
        scheduler.fire()
        clock.advance(0.1)
        scheduler.fire()
        driver.event(run, AgentStreamEvent(kind: .toolResult(toolUseID: "b1", text: "Build complete", isError: false)))
        clock.advance(0.01)
        driver.runFinished(run, spoken: nil, failure: "it went quiet for 120 s")
        scheduler.fire()

        expectGolden(world.log.normalized, Self.agentCollapseGolden, "agentCollapse")
    }

    /// An amendment accumulates without showing, schedules nothing, and lands
    /// once.
    @Test("authored amendment: nothing shown mid-stream, one landing")
    func authoredAmendment() async throws {
        let world = World()
        let clock = world.clock, scheduler = world.scheduler
        world.surfaces.surface.seed(id: "answer-1", document: IslandDocument(
            text: previousDocument, status: .complete, source: .authored(jobID: UUID(), model: "m")))
        var steps = lines(amendedDocument)
        steps.insert(.main { clock.advance(0.3); scheduler.fire() }, at: 3)
        steps.append(.chunk("SPOKEN: Two new blocks explain the ninety seconds."))
        let subject = world.author(runner: scriptedRunner(
            [steps], results: [outcome(amendedDocument, spoken: "Two new blocks explain the ninety seconds.")]))
        let job = try #require(subject.author(
            boardID: world.board,
            source: .amend(existingDocument: previousDocument, question: "why ninety seconds?",
                           anchorBlockID: "s2", material: .lookup(detail: "the suite recompiles", facts: "[]", terms: [])),
            title: "why ninety seconds?", parentIslandID: nil, anchor: nil, into: "answer-1"
        ))
        await subject.wait(for: job.id)
        scheduler.fire()

        expectGolden(world.log.normalized, Self.authoredAmendmentGolden, "authoredAmendment")
    }

    /// A first pass with an undefined name: it streams and pushes, leaves a
    /// trailing push armed, then the repair pass is silenced — the armed
    /// timer fires into a silent stream and shows nothing — and the repair
    /// lands whole. Then the island reports a figure error, and the
    /// render-error retry streams silently and relands once.
    @Test("authored silence: a repair pass and a render-error retry show nothing until they land")
    func authoredSilentPasses() async throws {
        let world = World()
        let clock = world.clock, scheduler = world.scheduler
        let broken = """
            root = Card([h, p, q])
            h = CardHeader("Cold start", "Why it is slow")
            p = Prose("The model loads on first use.")
            """
        var first = lines(broken)
        first.insert(.main { clock.advance(0.3) }, at: 1)
        first.append(.chunk("SPOKEN: The explanation is on the canvas."))
        var second = lines(cardText)
        second.insert(.main { clock.advance(0.3); scheduler.fire() }, at: 1)
        second.append(.main { clock.advance(0.3); scheduler.fire() })
        var third = lines(cardText.replacingOccurrences(of: "first use", with: "first call"))
        third.insert(.main { clock.advance(0.3); scheduler.fire() }, at: 2)
        let subject = world.author(runner: scriptedRunner(
            [first, second, third],
            results: [
                outcome(broken, spoken: "The explanation is on the canvas."),
                outcome(cardText, spoken: "The explanation is on the canvas."),
                outcome(cardText.replacingOccurrences(of: "first use", with: "first call"),
                        spoken: "The explanation is on the canvas."),
            ]))
        let job = try #require(subject.author(
            boardID: world.board, source: .lookup(brief: "why is cold start slow?", detail: "d", facts: "[]", terms: []),
            title: "Cold start", parentIslandID: nil, anchor: nil
        ))
        await subject.wait(for: job.id)
        world.log.add("retried=\(await subject.fixingRenderErrors(islandID: job.islandID, errors: ["no node named p2"]))")
        scheduler.fire()

        expectGolden(world.log.normalized, Self.authoredSilentPassesGolden, "authoredSilentPasses")
    }

    // MARK: - Goldens (recorded from the code before StreamingIslandWriter)

    static let authoredMintedLookupGolden: [String] = [
        "t=0.000 mint id=answer-<id1> type=openui title=\"Cold start\" parent=parent-1 cause=lookup text=\"\"",
        "t=0.000 edge from=parent-1 to=answer-<id1> label=\"Cold start\"",
        "trace authoring island start id=answer-<id1> board=00000000 parent=parent-1 model=claude-sonnet-5 source=lookup question_chars=23 parent_bytes=0 new_material_bytes=3",
        "t=0.000 update id=answer-<id1> journal=false title=nil status=streaming spoken=nil rev=0 text=\"root = Card([h, p])\\n\"",
        "trace authoring push id=answer-<id1> bytes=20",
        "t=0.000 schedule delay=0.250",
        "t=0.250 fire 1",
        "t=0.250 update id=answer-<id1> journal=false title=nil status=streaming spoken=nil rev=0 text=\"root = Card([h, p])\\nh = CardHeader(\\\"Cold start\\\", \\\"Why it is slow\\\")\\np = Prose(\\\"The model loads on first use.\\\")\\n\"",
        "trace authoring push id=answer-<id1> bytes=110",
        "trace authoring first block id=answer-<id1> bytes=110",
        "trace authoring show new island id=answer-<id1>",
        "t=0.250 show answer-<id1> part=nil takeCamera=false",
        "t=0.250 hook first content answer-<id1>",
        "t=0.250 schedule delay=0.250",
        "t=0.550 fire 1",
        "t=0.550 update id=answer-<id1> journal=false title=nil status=streaming spoken=nil rev=0 text=\"root = Card([h, p])\\nh = CardHeader(\\\"Cold start\\\", \\\"Why it is slow\\\")\\np = Prose(\\\"The model loads on first use.\\\")\\nSPOKEN: The explanation is on the canvas.\"",
        "trace authoring push id=answer-<id1> bytes=151",
        "trace authoring timing id=answer-<id1> source=lookup ttfb_ms=0 total_ms=650 out_bytes=151 chunks=6 chunks_per_s=9.2",
        "t=0.650 update id=answer-<id1> journal=true title=Optional(\"Cold start\") status=complete spoken=Optional(\"The explanation is on the canvas.\") rev=1 text=\"root = Card([h, p])\\nh = CardHeader(\\\"Cold start\\\", \\\"Why it is slow\\\")\\np = Prose(\\\"The model loads on first use.\\\")\"",
        "trace authoring finish id=answer-<id1> failed=false bytes=109",
        "t=0.650 fire 0",
    ]
    static let agentHandoverGolden: [String] = [
        "t=0.000 mint id=working-<id1> type=openui title=\"Claude — how does the lookup lane fork?\" parent=nil cause=working_island_spoken text=\"root = Card([header, progress, synthesis])\\nheader = CardHeader(\\\"Claude — how does the lookup lane fork?\\\", \\\"\\\")\\nprogress = RunStatus(\\\"active\\\", \\\"0:00\\\", \\\"0\\\", \\\"0\\\", \\\"0s\\\")\\nsynthesis = Synthesis(\\\"Working…\\\")\"",
        "t=0.000 schedule delay=1.000",
        "trace working island start id=working-<id1> board=00000000 parent=none rule=none",
        "t=0.000 schedule delay=60.000",
        "t=0.000 update id=working-<id1> journal=false title=nil status=streaming spoken=nil rev=0 text=\"root = Card([header, progress, synthesis, timeline])\\nheader = CardHeader(\\\"Claude — how does the lookup lane fork?\\\", \\\"\\\")\\nprogress = RunStatus(\\\"active\\\", \\\"0:00\\\", \\\"1\\\", \\\"1\\\", \\\"0s\\\")\\nsynthesis = Synthesis(\\\"Working…\\\")\\nc1 = TimelineStep(\\\"c1\\\", \\\"Reading LookupRunner.swift\\\", \\\"Read\\\", \\\"active\\\", \\\"now\\\", \\\"\\\", \\\"Reading LookupRunner.swift\\\", \\\"{\\\\n  \\\\\\\"file_path\\\\\\\": \\\\\\\"/x/LookupRunner.swift\\\\\\\"\\\\n}\\\", \\\"\\\")\\ntimeline = Timeline([c1])\"",
        "trace working island push id=working-<id1> bytes=407",
        "t=0.100 schedule delay=0.150",
        "t=0.250 fire 3",
        "t=0.250 schedule delay=1.000",
        "t=0.250 update id=working-<id1> journal=false title=nil status=streaming spoken=nil rev=0 text=\"root = Card([header, progress, synthesis, timeline])\\nheader = CardHeader(\\\"Claude — how does the lookup lane fork?\\\", \\\"\\\")\\nprogress = RunStatus(\\\"active\\\", \\\"0:00\\\", \\\"1\\\", \\\"1\\\", \\\"0s\\\")\\nsynthesis = Synthesis(\\\"Two files, both in the lookup lane.\\\")\\nc1 = TimelineStep(\\\"c1\\\", \\\"Reading LookupRunner.swift\\\", \\\"Read\\\", \\\"active\\\", \\\"now\\\", \\\"\\\", \\\"Reading LookupRunner.swift\\\", \\\"{\\\\n  \\\\\\\"file_path\\\\\\\": \\\\\\\"/x/LookupRunner.swift\\\\\\\"\\\\n}\\\", \\\"ok\\\")\\ntimeline = Timeline([c1])\"",
        "trace working island push id=working-<id1> bytes=434",
        "t=0.250 schedule delay=60.000",
        "t=0.250 schedule delay=0.250",
        "t=1.250 fire 3",
        "t=1.250 schedule delay=1.000",
        "t=1.250 update id=working-<id1> journal=false title=nil status=streaming spoken=nil rev=0 text=\"root = Card([header, progress, synthesis, timeline])\\nheader = CardHeader(\\\"Claude — how does the lookup lane fork?\\\", \\\"\\\")\\nprogress = RunStatus(\\\"active\\\", \\\"0:01\\\", \\\"2\\\", \\\"1\\\", \\\"1s\\\")\\nsynthesis = Synthesis(\\\"Two files, both in the lookup lane.\\\")\\nc1 = TimelineStep(\\\"c1\\\", \\\"Reading LookupRunner.swift\\\", \\\"Read\\\", \\\"done\\\", \\\"now\\\", \\\"\\\", \\\"Reading LookupRunner.swift\\\", \\\"{\\\\n  \\\\\\\"file_path\\\\\\\": \\\\\\\"/x/LookupRunner.swift\\\\\\\"\\\\n}\\\", \\\"ok\\\")\\nc2 = TimelineStep(\\\"c2\\\", \\\"Two files, both in the lookup lane.\\\", \\\"Grep\\\", \\\"active\\\", \\\"now\\\", \\\"\\\", \\\"Searching for \\\'fork\\\'\\\", \\\"{\\\\n  \\\\\\\"pattern\\\\\\\": \\\\\\\"fork\\\\\\\"\\\\n}\\\", \\\"\\\")\\ntimeline = Timeline([c1, c2])\"",
        "trace working island push id=working-<id1> bytes=589",
        "t=1.260 schedule delay=0.240",
        "t=47.260 update id=working-<id1> journal=false title=nil status=streaming spoken=nil rev=0 text=\"root = Card([header, progress, synthesis, timeline])\\nheader = CardHeader(\\\"Claude — how does the lookup lane fork?\\\", \\\"\\\")\\nprogress = RunStatus(\\\"active\\\", \\\"0:01\\\", \\\"2\\\", \\\"1\\\", \\\"0s\\\")\\nsynthesis = Synthesis(\\\"Two files, both in the lookup lane.\\\")\\nc1 = TimelineStep(\\\"c1\\\", \\\"Reading LookupRunner.swift\\\", \\\"Read\\\", \\\"done\\\", \\\"now\\\", \\\"\\\", \\\"Reading LookupRunner.swift\\\", \\\"{\\\\n  \\\\\\\"file_path\\\\\\\": \\\\\\\"/x/LookupRunner.swift\\\\\\\"\\\\n}\\\", \\\"ok\\\")\\nc2 = TimelineStep(\\\"c2\\\", \\\"Two files, both in the lookup lane.\\\", \\\"Grep\\\", \\\"active\\\", \\\"now\\\", \\\"\\\", \\\"Searching for \\\'fork\\\'\\\", \\\"{\\\\n  \\\\\\\"pattern\\\\\\\": \\\\\\\"fork\\\\\\\"\\\\n}\\\", \\\"3 matches\\\")\\ntimeline = Timeline([c1, c2])\"",
        "t=47.260 update id=working-<id1> journal=true title=nil status=complete spoken=Optional(\"it forks at the router\") rev=1 text=\"root = Card([w_fold, w_found])\\nw_found = TextContent(\\\"Two files, both in the lookup lane.\\\")\\nw_c1 = TimelineStep(\\\"w_c1\\\", \\\"Reading LookupRunner.swift\\\", \\\"Read\\\", \\\"done\\\", \\\"now\\\", \\\"\\\", \\\"Reading LookupRunner.swift\\\", \\\"{\\\\n  \\\\\\\"file_path\\\\\\\": \\\\\\\"/x/LookupRunner.swift\\\\\\\"\\\\n}\\\", \\\"ok\\\")\\nw_c2 = TimelineStep(\\\"w_c2\\\", \\\"Two files, both in the lookup lane.\\\", \\\"Grep\\\", \\\"done\\\", \\\"now\\\", \\\"\\\", \\\"Searching for \\\'fork\\\'\\\", \\\"{\\\\n  \\\\\\\"pattern\\\\\\\": \\\\\\\"fork\\\\\\\"\\\\n}\\\", \\\"3 matches\\\")\\nw_timeline = Timeline([w_c1, w_c2])\\nw_worked = AccordionItem(\\\"w_worked\\\", \\\"How I explored it · 2 tool calls, 1 file, 0:47\\\", [w_timeline])\\nw_fold = Accordion([w_worked])\"",
        "trace working island handover id=working-<id1> steps=2 elapsed=47s",
        "handover island=working-<id1> steps=2 root=w_fold statements=5",
        "trace authoring island start id=working-<id1> board=00000000 parent=none model=claude-sonnet-5 source=lookup question_chars=30 parent_bytes=0 new_material_bytes=3",
        "t=47.260 update id=working-<id1> journal=false title=nil status=complete spoken=Optional(\"it forks at the router\") rev=1 text=\"root = Card([w_fold, h, p])\\nw_c1 = TimelineStep(\\\"w_c1\\\", \\\"Reading LookupRunner.swift\\\", \\\"Read\\\", \\\"done\\\", \\\"now\\\", \\\"\\\", \\\"Reading LookupRunner.swift\\\", \\\"{\\\\n  \\\\\\\"file_path\\\\\\\": \\\\\\\"/x/LookupRunner.swift\\\\\\\"\\\\n}\\\", \\\"ok\\\")\\nw_c2 = TimelineStep(\\\"w_c2\\\", \\\"Two files, both in the lookup lane.\\\", \\\"Grep\\\", \\\"done\\\", \\\"now\\\", \\\"\\\", \\\"Searching for \\\'fork\\\'\\\", \\\"{\\\\n  \\\\\\\"pattern\\\\\\\": \\\\\\\"fork\\\\\\\"\\\\n}\\\", \\\"3 matches\\\")\\nw_timeline = Timeline([w_c1, w_c2])\\nw_worked = AccordionItem(\\\"w_worked\\\", \\\"How I explored it · 2 tool calls, 1 file, 0:47\\\", [w_timeline])\\nw_fold = Accordion([w_worked])\"",
        "trace authoring push id=working-<id1> bytes=533",
        "t=47.360 schedule delay=0.150",
        "t=47.560 fire 3",
        "t=47.560 update id=working-<id1> journal=false title=nil status=complete spoken=Optional(\"it forks at the router\") rev=1 text=\"root = Card([w_fold, h, p])\\nh = CardHeader(\\\"The fork\\\", \\\"Where the lane splits\\\")\\np = Prose(\\\"At the router.\\\")\\nw_c1 = TimelineStep(\\\"w_c1\\\", \\\"Reading LookupRunner.swift\\\", \\\"Read\\\", \\\"done\\\", \\\"now\\\", \\\"\\\", \\\"Reading LookupRunner.swift\\\", \\\"{\\\\n  \\\\\\\"file_path\\\\\\\": \\\\\\\"/x/LookupRunner.swift\\\\\\\"\\\\n}\\\", \\\"ok\\\")\\nw_c2 = TimelineStep(\\\"w_c2\\\", \\\"Two files, both in the lookup lane.\\\", \\\"Grep\\\", \\\"done\\\", \\\"now\\\", \\\"\\\", \\\"Searching for \\\'fork\\\'\\\", \\\"{\\\\n  \\\\\\\"pattern\\\\\\\": \\\\\\\"fork\\\\\\\"\\\\n}\\\", \\\"3 matches\\\")\\nw_timeline = Timeline([w_c1, w_c2])\\nw_worked = AccordionItem(\\\"w_worked\\\", \\\"How I explored it · 2 tool calls, 1 file, 0:47\\\", [w_timeline])\\nw_fold = Accordion([w_worked])\"",
        "trace authoring push id=working-<id1> bytes=613",
        "t=47.560 schedule delay=0.250",
        "trace authoring timing id=working-<id1> source=lookup ttfb_ms=0 total_ms=299 out_bytes=131 chunks=4 chunks_per_s=13.3",
        "t=47.560 update id=working-<id1> journal=true title=Optional(\"The fork\") status=complete spoken=Optional(\"It forks at the router.\") rev=2 text=\"root = Card([w_fold, h, p])\\nh = CardHeader(\\\"The fork\\\", \\\"Where the lane splits\\\")\\np = Prose(\\\"At the router.\\\")\\nw_c1 = TimelineStep(\\\"w_c1\\\", \\\"Reading LookupRunner.swift\\\", \\\"Read\\\", \\\"done\\\", \\\"now\\\", \\\"\\\", \\\"Reading LookupRunner.swift\\\", \\\"{\\\\n  \\\\\\\"file_path\\\\\\\": \\\\\\\"/x/LookupRunner.swift\\\\\\\"\\\\n}\\\", \\\"ok\\\")\\nw_c2 = TimelineStep(\\\"w_c2\\\", \\\"Two files, both in the lookup lane.\\\", \\\"Grep\\\", \\\"done\\\", \\\"now\\\", \\\"\\\", \\\"Searching for \\\'fork\\\'\\\", \\\"{\\\\n  \\\\\\\"pattern\\\\\\\": \\\\\\\"fork\\\\\\\"\\\\n}\\\", \\\"3 matches\\\")\\nw_timeline = Timeline([w_c1, w_c2])\\nw_worked = AccordionItem(\\\"w_worked\\\", \\\"How I explored it · 2 tool calls, 1 file, 0:47\\\", [w_timeline])\\nw_fold = Accordion([w_worked])\"",
        "trace authoring finish id=working-<id1> failed=false bytes=613",
        "t=47.560 fire 1",
    ]
    static let agentCollapseGolden: [String] = [
        "t=0.000 mint id=working-<id1> type=openui title=\"Claude — why is the build slow?\" parent=clicked-1 cause=working_island_spoken text=\"root = Card([header, progress, synthesis])\\nheader = CardHeader(\\\"Claude — why is the build slow?\\\", \\\"\\\")\\nprogress = RunStatus(\\\"active\\\", \\\"0:00\\\", \\\"0\\\", \\\"0\\\", \\\"0s\\\")\\nsynthesis = Synthesis(\\\"Working…\\\")\"",
        "t=0.000 edge from=clicked-1 to=working-<id1> label=\"why is the build slow?\"",
        "t=0.000 schedule delay=1.000",
        "trace working island start id=working-<id1> board=00000000 parent=clicked-1 rule=click",
        "t=0.000 update id=working-<id1> journal=false title=nil status=streaming spoken=nil rev=0 text=\"root = Card([header, progress, synthesis, timeline])\\nheader = CardHeader(\\\"Claude — why is the build slow?\\\", \\\"\\\")\\nprogress = RunStatus(\\\"active\\\", \\\"0:00\\\", \\\"0\\\", \\\"0\\\", \\\"0s\\\")\\nsynthesis = Synthesis(\\\"Working…\\\")\\nc1 = TimelineStep(\\\"c1\\\", \\\"Thinking\\\", \\\"\\\", \\\"active\\\", \\\"now\\\", \\\"Look at the build log first.\\\", \\\"\\\", \\\"\\\", \\\"\\\")\\ntimeline = Timeline([c1])\"",
        "trace working island push id=working-<id1> bytes=331",
        "t=0.000 schedule delay=60.000",
        "t=0.000 schedule delay=0.250",
        "t=0.350 fire 3",
        "t=0.350 schedule delay=1.000",
        "t=0.350 update id=working-<id1> journal=false title=nil status=streaming spoken=nil rev=0 text=\"root = Card([header, progress, synthesis, timeline])\\nheader = CardHeader(\\\"Claude — why is the build slow?\\\", \\\"\\\")\\nprogress = RunStatus(\\\"active\\\", \\\"0:00\\\", \\\"1\\\", \\\"0\\\", \\\"0s\\\")\\nsynthesis = Synthesis(\\\"Building.\\\")\\nc1 = TimelineStep(\\\"c1\\\", \\\"Running swift\\\", \\\"Bash\\\", \\\"active\\\", \\\"now\\\", \\\"Look at the build log first.\\\", \\\"swift build\\\", \\\"swift build\\\", \\\"\\\")\\ntimeline = Timeline([c1])\"",
        "trace working island push id=working-<id1> bytes=361",
        "t=0.450 schedule delay=0.150",
        "t=61.450 fire 2",
        "t=61.450 schedule delay=1.000",
        "t=61.450 update id=working-<id1> journal=false title=nil status=streaming spoken=nil rev=0 text=\"root = Card([header, progress, synthesis, timeline])\\nheader = CardHeader(\\\"Claude — why is the build slow?\\\", \\\"\\\")\\nprogress = RunStatus(\\\"active\\\", \\\"1:01\\\", \\\"1\\\", \\\"0\\\", \\\"61s\\\")\\nsynthesis = Synthesis(\\\"Still building.\\\")\\nc1 = TimelineStep(\\\"c1\\\", \\\"Running swift\\\", \\\"Bash\\\", \\\"active\\\", \\\"now\\\", \\\"Look at the build log first.\\\", \\\"swift build\\\", \\\"swift build\\\", \\\"\\\")\\ntimeline = Timeline([c1])\"",
        "trace working island push id=working-<id1> bytes=368",
        "t=61.550 fire 1",
        "t=61.550 schedule delay=0.150",
        "t=61.550 schedule delay=1.000",
        "t=61.560 update id=working-<id1> journal=false title=nil status=streaming spoken=nil rev=0 text=\"root = Card([header, progress, synthesis, timeline])\\nheader = CardHeader(\\\"Claude — why is the build slow?\\\", \\\"\\\")\\nprogress = RunStatus(\\\"active\\\", \\\"1:02\\\", \\\"1\\\", \\\"0\\\", \\\"0s\\\")\\nsynthesis = Synthesis(\\\"Still building.\\\")\\nc1 = TimelineStep(\\\"c1\\\", \\\"Running swift\\\", \\\"Bash\\\", \\\"active\\\", \\\"now\\\", \\\"Look at the build log first.\\\", \\\"swift build\\\", \\\"swift build\\\", \\\"Build complete\\\")\\ntimeline = Timeline([c1])\"",
        "t=61.560 update id=working-<id1> journal=true title=nil status=failed(reason: \"it went quiet for 120 s\") spoken=nil rev=1 text=\"root = Card([header, progress, timeline, outcome])\\nheader = CardHeader(\\\"Claude — why is the build slow?\\\", \\\"\\\")\\nprogress = RunStatus(\\\"error\\\", \\\"1:02\\\", \\\"1\\\", \\\"0\\\", \\\"\\\")\\nc1 = TimelineStep(\\\"c1\\\", \\\"Running swift\\\", \\\"Bash\\\", \\\"done\\\", \\\"now\\\", \\\"Look at the build log first.\\\", \\\"swift build\\\", \\\"swift build\\\", \\\"Build complete\\\")\\ntimeline = Timeline([c1])\\noutcome = Callout(\\\"error\\\", \\\"Status\\\", \\\"it went quiet for 120 s\\\")\"",
        "t=61.560 minimize id=working-<id1> true",
        "trace working island finish id=working-<id1> failed=true",
        "t=61.560 fire 2",
    ]
    static let authoredAmendmentGolden: [String] = [
        "trace authoring island start id=answer-1 board=00000000 parent=none model=claude-sonnet-5 source=amend question_chars=19 parent_bytes=254 new_material_bytes=22",
        "t=0.300 fire 0",
        "trace authoring timing id=answer-1 source=amend ttfb_ms=0 total_ms=300 out_bytes=428 chunks=9 chunks_per_s=30.0",
        "trace authoring overlap id=answer-1 parent=answer-1 source=amend same_statements=5/6 new_statements=2 changed_statements=1",
        "t=0.300 update id=answer-1 journal=true title=Optional(\"Cold start\") status=complete spoken=Optional(\"Two new blocks explain the ninety seconds.\") rev=1 text=\"root = Card([h, s1, s2, ans])\\nh = CardHeader(\\\"Cold start\\\", \\\"Why the suite is slow\\\")\\ns1 = SectionItem(\\\"s1\\\", \\\"What happens\\\", [b1])\\nb1 = Prose(\\\"The model loads on first use.\\\")\\ns2 = SectionItem(\\\"s2\\\", \\\"The parser suite\\\", [b2])\\nb2 = Prose(\\\"It compiles every file.\\\")\\nans = SectionItem(\\\"ans\\\", \\\"Why ninety seconds\\\", [ansBody])\\nansBody = Prose(\\\"The suite recompiles all 159 test files.\\\")\"",
        "t=0.300 amended answer-1 changed=[\"ans\", \"ansBody\"]",
        "t=0.300 show answer-1 part=ans takeCamera=false",
        "trace authoring finish id=answer-1 failed=false bytes=377 changed=ans,ansBody",
        "t=0.300 fire 0",
    ]
    static let authoredSilentPassesGolden: [String] = [
        "t=0.000 mint id=answer-<id1> type=openui title=\"Cold start\" parent=nil cause=lookup text=\"\"",
        "trace authoring island start id=answer-<id1> board=00000000 parent=none model=claude-sonnet-5 source=lookup question_chars=23 parent_bytes=0 new_material_bytes=3",
        "t=0.000 update id=answer-<id1> journal=false title=nil status=streaming spoken=nil rev=0 text=\"root = Card([h, p, q])\\n\"",
        "trace authoring push id=answer-<id1> bytes=23",
        "t=0.300 update id=answer-<id1> journal=false title=nil status=streaming spoken=nil rev=0 text=\"root = Card([h, p, q])\\nh = CardHeader(\\\"Cold start\\\", \\\"Why it is slow\\\")\\n\"",
        "trace authoring push id=answer-<id1> bytes=70",
        "t=0.300 schedule delay=0.250",
        "trace authoring errors job=<id1> undefined=1 unshown=0",
        "t=0.600 fire 1",
        "t=0.900 fire 0",
        "trace authoring timing id=answer-<id1> source=lookup ttfb_ms=0 total_ms=900 out_bytes=110 chunks=7 chunks_per_s=7.8",
        "t=0.900 update id=answer-<id1> journal=true title=Optional(\"Cold start\") status=complete spoken=Optional(\"The explanation is on the canvas.\") rev=1 text=\"root = Card([h, p])\\nh = CardHeader(\\\"Cold start\\\", \\\"Why it is slow\\\")\\np = Prose(\\\"The model loads on first use.\\\")\"",
        "trace authoring finish id=answer-<id1> failed=false bytes=109",
        "trace authoring show new island id=answer-<id1>",
        "t=0.900 show answer-<id1> part=nil takeCamera=false",
        "trace authoring render errors job=<id1> count=1",
        "t=1.200 fire 0",
        "t=1.200 update id=answer-<id1> journal=true title=Optional(\"Cold start\") status=complete spoken=Optional(\"The explanation is on the canvas.\") rev=2 text=\"root = Card([h, p])\\nh = CardHeader(\\\"Cold start\\\", \\\"Why it is slow\\\")\\np = Prose(\\\"The model loads on first call.\\\")\"",
        "trace authoring render errors relanded id=answer-<id1> bytes=110",
        "retried=true",
        "t=1.200 fire 0",
    ]
}
