import Foundation
import Testing
@testable import Base
@testable import Runtime
@testable import Stage
@testable import Compose
@testable import TestSupport

// VOI-28, the generative-UI ticket — T8: the working island driver. Same
// harness shape `BoardCanvasConversationTests` uses (a coordinator built
// with an in-memory journal collector and a `(islandID, message)` collector
// standing in for the page transport), registered under a board id so the
// driver can find it the same way `AppModel` does.

// MARK: - Recorders

@MainActor
private final class EventLog {
    private(set) var collected: [JournalEvent] = []
    func append(_ event: JournalEvent) { collected.append(event) }
}

@MainActor
private final class SentLog {
    private(set) var collected: [(id: String, message: IslandOutbound)] = []
    func append(_ id: String, _ message: IslandOutbound) {
        collected.append((id: id, message: message))
    }
}

private final class NeverFiresClock: DeltaCoalescerClock, @unchecked Sendable {
    func now() async -> TimeInterval { 0 }
    func scheduleFlush(deadline: TimeInterval, action: @escaping @Sendable () async -> Void) async {}
}

/// A scheduler the test drives by hand: `scheduler(_:_:)` just records the
/// pending action instead of ever calling `Task.sleep`, and `fire()` runs
/// every action recorded so far (oldest first), same as a real timer
/// finally landing.
///
/// The delay is kept beside the action since VOI-93, because the driver now
/// arms two kinds of timer on this one seam — the push throttle's quarter
/// second and the overdue-call check's minute — and a test that wants to
/// count one must be able to tell them apart. `fire()` still fires both;
/// the overdue check re-reads the clock and reports nothing when a hand-driven
/// timer lands before its time, which is what keeps that safe.
@MainActor
private final class ManualScheduler {
    private(set) var pending: [(delay: TimeInterval, action: @MainActor () -> Void)] = []

    func schedule(_ delay: TimeInterval, _ action: @escaping @MainActor () -> Void) {
        pending.append((delay: delay, action: action))
    }

    func count(delay: TimeInterval) -> Int { pending.filter { $0.delay == delay }.count }

    func fire() {
        let actions = pending
        pending.removeAll()
        for entry in actions { entry.action() }
    }
}

/// A clock the test moves by hand — `advance(by:)` — so the throttle's
/// "has an interval elapsed" check is exercised deterministically.
@MainActor
private final class ManualClock {
    private(set) var now = Date(timeIntervalSince1970: 1_800_000_000)
    func advance(by interval: TimeInterval) { now = now.addingTimeInterval(interval) }
}

@MainActor
private func makeCoordinator(boardID: UUID = UUID()) -> (BoardCanvasCoordinator, EventLog, SentLog) {
    let eventLog = EventLog()
    let sentLog = SentLog()
    let coordinator = BoardCanvasCoordinator(
        boardID: boardID,
        sessionID: "sess-1",
        events: [],
        appendEvent: { eventLog.append($0) },
        narrationSink: { _ in },
        sendToPage: { id, message in sentLog.append(id, message) },
        clock: NeverFiresClock()
    )
    return (coordinator, eventLog, sentLog)
}

private func run(id: UUID = UUID(), brief: String = "how does the lookup lane fork?",
                 scope: ConversationScope,
                 originIslandID: String? = nil,
                 purpose: WorkRun.Purpose = .person) -> WorkRun {
    WorkRun(
        id: id, brief: brief, cwd: "/repo", parentSessionID: nil, verb: .claude,
        scope: scope, startedAt: Date(), state: .running, finishedAt: nil,
        originIslandID: originIslandID,
        purpose: purpose
    )
}

@Suite("WorkingIslandDriver")
struct WorkingIslandDriverTests {

    @Test("the folded work summary names the dispatched model and reasoning level")
    @MainActor
    func foldedWorkSummaryNamesModelAndReasoning() {
        let title = WorkingIslandDriver.foldTitle(
            elapsed: 188, steps: 7, files: 0,
            model: "gpt-5.6-terra", reasoningEffort: .high
        )

        // a043afbe: the fold is one small line; zero files is left out.
        #expect(title == "Explored · 7 tool calls · 3:08 · gpt-5.6-terra · high reasoning")
        #expect(!title.localizedCaseInsensitiveContains("jev"))
    }

    // MARK: - VOI-132: a lookup the author asked stays off the board

    /// `AppModel` wires five hooks — `onStarted`, `onEvent`, `onAnswered`,
    /// `onFailed`, `onCancelled` — and all five drive something a person
    /// sees: a working island, a second island authored from the answer, a
    /// banner, a sentence spoken aloud. The author's private question to the
    /// board's agent must drive none of them. The gate is a static here, not
    /// five `if`s in `AppModel`, because `AppModel` is in the app target and
    /// nothing in it can be tested.
    @Test("a run the author asked for drives no island, and the person's does")
    func authorRunDrivesNoIsland() {
        let boardID = UUID()
        let scope = ConversationScope.board(id: boardID, sessionID: "sess-1")
        #expect(WorkingIslandDriver.drivesIslands(run(scope: scope)))
        #expect(!WorkingIslandDriver.drivesIslands(run(scope: scope, purpose: .author)))
    }

    /// The gate is the caller's, not `runStarted`'s: `runStarted` is also
    /// reached by the restore path and by tests, and a driver that silently
    /// refused some runs would be a second rule in a second place.
    @Test("the driver itself still mints for a run handed to it directly")
    @MainActor
    func theGateIsTheCallersNotTheDrivers() {
        let boardID = UUID()
        let (coordinator, _, _) = makeCoordinator(boardID: boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(coordinator, for: boardID)
        let driver = WorkingIslandDriver(registry: registry)

        let lookup = run(scope: .board(id: boardID, sessionID: "sess-1"), purpose: .author)
        driver.runStarted(lookup)
        #expect(coordinator.document[WorkingIslandDriver.islandID(for: lookup)] != nil,
                "the driver does what it is told; AppModel is what does not tell it")
    }

    @Test("runStarted mints a working island whose document starts with root = Card(")
    @MainActor
    func mintsWorkingIsland() {
        let boardID = UUID()
        let (coordinator, _, _) = makeCoordinator(boardID: boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(coordinator, for: boardID)
        let driver = WorkingIslandDriver(registry: registry)

        let lookup = run(scope: .board(id: boardID, sessionID: "sess-1"))
        driver.runStarted(lookup)

        let id = WorkingIslandDriver.islandID(for: lookup)
        #expect(id == "working-\(lookup.id.uuidString.lowercased())")
        let island = coordinator.document[id]
        #expect(island != nil)
        #expect(island?.island?.document?.text.hasPrefix("root = Card(") == true)
    }

    @Test("a second run started from a click on an answer island gets an edge from it, labelled with the brief")
    @MainActor
    func edgeFromClickedAnswer() {
        let boardID = UUID()
        let (coordinator, _, _) = makeCoordinator(boardID: boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(coordinator, for: boardID)
        let driver = WorkingIslandDriver(registry: registry)

        _ = coordinator.mintIsland(
            id: "answer-1", type: "openui", title: "Answer",
            document: IslandDocument(source: .authored(jobID: UUID(), model: "m")), parentIslandID: nil
        )
        let lookup = run(brief: "why does IslandPlacer fall back?", scope: .board(id: boardID, sessionID: "sess-1"),
                         originIslandID: "answer-1")
        driver.runStarted(lookup)

        let id = WorkingIslandDriver.islandID(for: lookup)
        let edges = coordinator.conversationEdges()
        #expect(edges.contains { $0.id == "edge-answer-1-\(id)" && $0.edge?.edgeLabel == lookup.brief })
    }

    /// VOI-96. A brief is a prompt — several hundred characters of
    /// instruction — and the arrow that names it was drawing every one of
    /// them across the board. The driver still hands `addConversationEdge`
    /// the whole brief; the rule that shortens it lives there, so this test
    /// asserts what the BOARD ends up with, not what the driver passed.
    @Test("a several-hundred-character brief mints an edge whose label is one line, not the brief")
    @MainActor
    func longBriefGetsAShortEdgeLabel() {
        let boardID = UUID()
        let (coordinator, _, _) = makeCoordinator(boardID: boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(coordinator, for: boardID)
        let driver = WorkingIslandDriver(registry: registry)

        _ = coordinator.mintIsland(
            id: "answer-1", type: "openui", title: "Answer",
            document: IslandDocument(source: .authored(jobID: UUID(), model: "m")), parentIslandID: nil
        )
        let brief = "Search the repository and project issue/ticket data for any ticket concerning"
            + " maximizing, resizing, or changing the Island window size. "
            + String(repeating: "Do not modify files. ", count: 13)
        let lookup = run(brief: brief, scope: .board(id: boardID, sessionID: "sess-1"), originIslandID: "answer-1")
        driver.runStarted(lookup)

        let id = WorkingIslandDriver.islandID(for: lookup)
        let edge = coordinator.conversationEdges().first { $0.id == "edge-answer-1-\(id)" }
        #expect(edge != nil)
        #expect(edge?.edge?.edgeLabel == BoardCanvasCoordinator.edgeLabel(for: brief))
        #expect(edge?.edge?.edgeLabel?.count ?? .max <= BoardCanvasCoordinator.maxEdgeLabelLength)
    }

    // MARK: - VOI-99: an edge means "related to", not "asked after"

    /// The defect the ticket exists to remove. Two spoken questions in a
    /// row, nothing focused, neither marked as continuing the other: two
    /// islands, no arrow. Before this, the second was linked to the first
    /// purely because the first was the last thing minted — a false claim
    /// on the board, and the owner works on several things at once.
    @Test("two unrelated runs in a row, nothing focused, produce two islands and no edge")
    @MainActor
    func unrelatedRunsGetNoEdge() {
        let boardID = UUID()
        let (coordinator, _, _) = makeCoordinator(boardID: boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(coordinator, for: boardID)
        let trace = TraceLog()
        let driver = WorkingIslandDriver(registry: registry, trace: { trace.accept($0) })

        let first = run(brief: "what is the India data-centre deal?",
                        scope: .board(id: boardID, sessionID: "sess-1"))
        driver.runStarted(first)
        let second = run(brief: "list my Linear tickets", scope: .board(id: boardID, sessionID: "sess-1"))
        driver.runStarted(second)

        #expect(coordinator.document[WorkingIslandDriver.islandID(for: first)] != nil)
        #expect(coordinator.document[WorkingIslandDriver.islandID(for: second)] != nil)
        #expect(coordinator.conversationEdges().isEmpty, "recency is not relatedness")
        #expect(trace.lines.filter { $0.contains("rule=none") }.count == 2)
    }

    /// Hand run v18: a refine of the breadth first search task started a new
    /// run whose island hung off the portfolio island, the latest minted. A
    /// later run of a task hangs off the task's own island.
    @Test("a later run of a task gets an edge from the task's own island, rule=task")
    @MainActor
    func laterRunOfATaskHangsOffItsIsland() {
        let boardID = UUID()
        let (coordinator, _, _) = makeCoordinator(boardID: boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(coordinator, for: boardID)
        let trace = TraceLog()
        let driver = WorkingIslandDriver(registry: registry, trace: { trace.accept($0) })

        _ = coordinator.mintIsland(
            id: "working-search", type: "openui", title: "Breadth first search",
            document: IslandDocument(source: .authored(jobID: UUID(), model: "m")), parentIslandID: nil
        )
        _ = coordinator.mintIsland(
            id: "answer-portfolio", type: "openui", title: "Portfolio",
            document: IslandDocument(source: .authored(jobID: UUID(), model: "m")), parentIslandID: nil
        )

        var lookup = run(brief: "breadth first search", scope: .board(id: boardID, sessionID: "sess-1"))
        lookup.result.hangsOff = "working-search"
        driver.runStarted(lookup)

        let id = WorkingIslandDriver.islandID(for: lookup)
        let edges = coordinator.conversationEdges()
        #expect(edges.contains { $0.id == "edge-working-search-\(id)" })
        #expect(!edges.contains { $0.id == "edge-answer-portfolio-\(id)" }, "not the latest island minted")
        #expect(trace.contains("rule=task"))
    }

    /// A click is related by construction, and must not depend on focus: the
    /// click that becomes a turn is made inside the island's own page, which
    /// is not the gesture that focuses it. So the flag stays FALSE here and
    /// the edge still has to appear.
    @Test("a click-originated run is parented to the clicked island with nothing focused and the flag false")
    @MainActor
    func clickOriginatedRunKeepsItsParent() {
        let boardID = UUID()
        let (coordinator, _, _) = makeCoordinator(boardID: boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(coordinator, for: boardID)
        let trace = TraceLog()
        let driver = WorkingIslandDriver(registry: registry, trace: { trace.accept($0) })

        _ = coordinator.mintIsland(
            id: "clicked-1", type: "openui", title: "Clicked",
            document: IslandDocument(source: .authored(jobID: UUID(), model: "m")), parentIslandID: nil
        )
        _ = coordinator.mintIsland(
            id: "answer-2", type: "openui", title: "Later",
            document: IslandDocument(source: .authored(jobID: UUID(), model: "m")), parentIslandID: nil
        )

        let lookup = run(brief: "why forking the parent?", scope: .board(id: boardID, sessionID: "sess-1"),
                         originIslandID: "clicked-1")
        driver.runStarted(lookup)

        let id = WorkingIslandDriver.islandID(for: lookup)
        #expect(coordinator.conversationEdges().contains { $0.id == "edge-clicked-1-\(id)" },
                "the arrow points at what was clicked, not at the last island minted")
        #expect(trace.contains("rule=click"))
    }

    @Test("three events within one interval push only once; the trailing push carries the latest render")
    @MainActor
    func throttlesPushes() {
        let boardID = UUID()
        let (coordinator, _, sent) = makeCoordinator(boardID: boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(coordinator, for: boardID)
        let scheduler = ManualScheduler()
        let clock = ManualClock()
        let driver = WorkingIslandDriver(registry: registry, clock: { clock.now }, scheduler: scheduler.schedule)

        let lookup = run(scope: .board(id: boardID, sessionID: "sess-1"))
        driver.runStarted(lookup)
        let id = WorkingIslandDriver.islandID(for: lookup)

        // Bring the host into existence and past `ready`, exactly the way
        // `BoardCanvasConversationTests` primes the page-transport stand-in.
        coordinator.host(for: id).handle(inbound: .unknown(type: "ready", raw: Data()))
        // Each document push now includes scenario restoration; the throttle
        // regulates authored document updates, not the number of bridge messages.
        let documentPushes = {
            sent.collected.filter { if case .setDocument = $0.message { return true }; return false }.count
        }
        let sentAfterReady = documentPushes()

        let toolUse = AgentStreamEvent(kind: .toolUse(id: "1", name: "Read", inputJSON: "{}"))
        driver.event(lookup, toolUse)
        // The first event ever pushes immediately — there is no prior push
        // to be within an interval of.
        #expect(documentPushes() == sentAfterReady + 1)

        driver.event(lookup, toolUse)
        driver.event(lookup, toolUse)
        // Both ride the same scheduled trailing push — no second push yet.
        #expect(documentPushes() == sentAfterReady + 1)
        #expect(scheduler.count(delay: WorkingIslandDriver.pushInterval) == 1,
                "one trailing push, however many events arrived behind it")

        clock.advance(by: WorkingIslandDriver.pushInterval)
        scheduler.fire()
        // The trailing push lands, carrying everything ingested since.
        #expect(documentPushes() == sentAfterReady + 2)
    }

    @Test("runFinished journals the completion, minimizes the island, and flushes a pending push first")
    @MainActor
    func finishesAndMinimizes() {
        let boardID = UUID()
        let (coordinator, events, _) = makeCoordinator(boardID: boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(coordinator, for: boardID)
        let scheduler = ManualScheduler()
        let clock = ManualClock()
        let driver = WorkingIslandDriver(registry: registry, clock: { clock.now }, scheduler: scheduler.schedule)

        let lookup = run(scope: .board(id: boardID, sessionID: "sess-1"))
        driver.runStarted(lookup)
        let id = WorkingIslandDriver.islandID(for: lookup)

        driver.event(lookup, AgentStreamEvent(kind: .toolUse(id: "1", name: "Read", inputJSON: "{}")))
        // A second event lands inside the same interval — still dirty,
        // still unflushed — right before the run finishes.
        clock.advance(by: 0.01)
        driver.event(lookup, AgentStreamEvent(kind: .toolUse(id: "2", name: "Grep", inputJSON: "{}")))

        let journalCountBeforeFinish = events.collected.count
        driver.runFinished(lookup, spoken: "found it", failure: nil)

        // Two journaled writes: the completed document, then the minimize
        // (a state change, so it journals too) — see `setMinimized`.
        #expect(events.collected.count == journalCountBeforeFinish + 2)
        let island = coordinator.document[id]
        #expect(island?.island?.minimized == true)
        #expect(island?.island?.document?.status == .complete)
        #expect(island?.island?.document?.spoken == "found it")
        #expect(island?.island?.document?.text.contains("found it") == true)
    }

    // MARK: - Handing over to the author (the owner's "merge them")

    /// The owner's ruling, 2026-09-07 evening: one island per question. When
    /// authoring is on, an answered run does not collapse into a Status
    /// callout and get out of the way — it folds its timeline into one closed
    /// section and hands the same island to the author, who writes the answer
    /// underneath.
    @Test("with authoring on, an answered run folds its timeline and hands the island over instead of collapsing")
    @MainActor
    func handsTheIslandOverWhenAuthoringIsOn() {
        let boardID = UUID()
        let (coordinator, _, _) = makeCoordinator(boardID: boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(coordinator, for: boardID)
        let clock = ManualClock()
        let driver = WorkingIslandDriver(
            registry: registry, authoringEnabled: { true },
            clock: { clock.now }, scheduler: ManualScheduler().schedule
        )

        let lookup = run(scope: .board(id: boardID, sessionID: "sess-1"))
        driver.runStarted(lookup)
        let id = WorkingIslandDriver.islandID(for: lookup)
        driver.event(lookup, AgentStreamEvent(kind: .toolUse(
            id: "1", name: "Read", inputJSON: #"{"file_path":"/x/LookupRunner.swift"}"#
        )))
        driver.event(lookup, AgentStreamEvent(kind: .toolUse(id: "2", name: "Grep", inputJSON: "{}")))
        driver.event(lookup, AgentStreamEvent(kind: .text(text: "Two files, both in the lookup lane.")))
        clock.advance(by: 48)
        driver.runFinished(lookup, spoken: "found it", failure: nil, authorFollows: true)

        // The island stays open — it is about to become the answer.
        let island = coordinator.document[id]
        #expect(island?.island?.minimized == false, "the answer lands here; collapsing it would hide the answer")
        let text = island?.island?.document?.text ?? ""
        // VOI-101: the seed is the found-so-far paragraph under the fold, not
        // a blank card — so a person watching has something to read while the
        // author is still writing.
        // a043afbe: the run folds into one small line UNDER the answer.
        #expect(text.hasPrefix("root = Card([w_found, w_fold])"))
        #expect(text.contains(#"w_found = TextContent("Two files, both in the lookup lane.")"#))
        // VOI-96: the steps hang off a `Timeline` inside the fold, which is
        // what carries the rail and the per-row state when a reader opens it.
        #expect(text.contains(#"w_fold = WorkFold("Explored · 2 tool calls · 1 file · 0:48", [w_timeline])"#))
        #expect(text.contains("w_timeline = Timeline([w_c1, w_c2])"))
        #expect(!text.contains("Status"), "the answer is the outcome now")
        #expect(island?.island?.document?.spoken == "found it")

        // And what the author needs to write into it.
        let handover = driver.takeHandover(for: lookup.id)
        #expect(handover?.islandID == id)
        #expect(handover?.steps == 2)
        #expect(handover?.elapsed == 48)
        #expect(handover?.foldRootID == "w_fold")
        #expect(handover?.foldStatements.contains(where: { $0.hasPrefix("w_fold = WorkFold(") }) == true)
        #expect(driver.takeHandover(for: lookup.id) == nil, "a handover is taken once")
    }

    /// A failed run has no answer to write, so nothing is handed over and the
    /// island behaves exactly as it did before this change: the reason in a
    /// Status callout, and out of the way.
    @Test("with authoring on, a FAILED run still collapses with its status callout")
    @MainActor
    func failureStillCollapsesWhenAuthoringIsOn() {
        let boardID = UUID()
        let (coordinator, _, _) = makeCoordinator(boardID: boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(coordinator, for: boardID)
        let driver = WorkingIslandDriver(registry: registry, authoringEnabled: { true })

        let lookup = run(scope: .board(id: boardID, sessionID: "sess-1"))
        driver.runStarted(lookup)
        driver.runFinished(lookup, spoken: nil, failure: "timed out")

        let island = coordinator.document[WorkingIslandDriver.islandID(for: lookup)]
        #expect(island?.island?.minimized == true)
        #expect(island?.island?.document?.text.contains(#"Callout("error", "Status", "timed out")"#) == true)
        #expect(driver.takeHandover(for: lookup.id) == nil)
    }

    /// The switch off is the whole of the old behaviour, unchanged — that is
    /// the promise the brief made and the one a person who turns authoring
    /// off is relying on.
    @Test("with authoring off, an answered run collapses with its status callout and hands nothing over")
    @MainActor
    func authoringOffIsExactlyTodaysBehaviour() {
        let boardID = UUID()
        let (coordinator, _, _) = makeCoordinator(boardID: boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(coordinator, for: boardID)
        let driver = WorkingIslandDriver(registry: registry, authoringEnabled: { false })

        let lookup = run(scope: .board(id: boardID, sessionID: "sess-1"))
        driver.runStarted(lookup)
        driver.runFinished(lookup, spoken: "found it", failure: nil)

        let island = coordinator.document[WorkingIslandDriver.islandID(for: lookup)]
        #expect(island?.island?.minimized == true)
        #expect(island?.island?.document?.text.contains(#"Callout("success", "Status", "found it")"#) == true)
        #expect(driver.takeHandover(for: lookup.id) == nil)
    }

    // MARK: - A call that has not answered (VOI-93)

    /// The second thing the owner watched on 2026-09-07: a run fired two MCP
    /// calls at once and neither answered for the full 300 s, with no
    /// permission request on the channel and nothing on the card to say so.
    /// The wait is now visible on the card while it is still happening.
    @MainActor
    @Test("a tool call still unanswered after the threshold says so on the card")
    func overdueCallSaysSoOnTheCard() {
        let boardID = UUID()
        let (coordinator, _, _) = makeCoordinator(boardID: boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(coordinator, for: boardID)
        let scheduler = ManualScheduler()
        let clock = ManualClock()
        let driver = WorkingIslandDriver(registry: registry, clock: { clock.now }, scheduler: scheduler.schedule)

        let lookup = run(scope: .board(id: boardID, sessionID: "sess-1"))
        driver.runStarted(lookup)
        let id = WorkingIslandDriver.islandID(for: lookup)

        driver.event(lookup, AgentStreamEvent(kind: .toolUse(id: "tu_1", name: "mcp__gbrain__search", inputJSON: "{}")))
        #expect(coordinator.document[id]?.island?.document?.text.contains("has not answered for") != true,
                "a call that has only just gone out is not overdue")

        clock.advance(by: WorkingIslandDriver.waitingThreshold)
        scheduler.fire()
        // The status strip's tick (VOI-101) lands in the same wake and takes
        // the interval's push with it, so the note itself rides the throttle's
        // trailing push a quarter-second behind — which is what a real timer
        // does too.
        clock.advance(by: WorkingIslandDriver.pushInterval)
        scheduler.fire()

        let text = coordinator.document[id]?.island?.document?.text ?? ""
        // VOI-93 + VOI-96: the note still lands on the waiting STEP rather
        // than in a callout at the foot of the card — that is the VOI-101
        // rule, and it survives — but the step is a `TimelineStep` now, so
        // the note is that row's `status` and its result line, drawn inline
        // and in amber, and the wording is PR #19's.
        #expect(text.contains("mcp__gbrain__search has not answered for 60 s"))
        #expect(text.contains(#""waiting""#))
        #expect(!text.contains("Callout(\"warning\""), "no separate warning callout row")
    }

    /// A timer that lands before its time — which is every timer, under a
    /// hand-driven scheduler — must report nothing. The check re-reads the
    /// clock rather than trusting the wake.
    @MainActor
    @Test("a check that fires early reports nothing")
    func earlyCheckSaysNothing() {
        let boardID = UUID()
        let (coordinator, _, _) = makeCoordinator(boardID: boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(coordinator, for: boardID)
        let scheduler = ManualScheduler()
        let clock = ManualClock()
        let driver = WorkingIslandDriver(registry: registry, clock: { clock.now }, scheduler: scheduler.schedule)

        let lookup = run(scope: .board(id: boardID, sessionID: "sess-1"))
        driver.runStarted(lookup)
        let id = WorkingIslandDriver.islandID(for: lookup)

        driver.event(lookup, AgentStreamEvent(kind: .toolUse(id: "tu_1", name: "Read", inputJSON: "{}")))
        clock.advance(by: WorkingIslandDriver.waitingThreshold - 1)
        scheduler.fire()

        #expect(coordinator.document[id]?.island?.document?.text.contains("has not answered for") != true)
    }

    /// A call that answered inside the threshold has nothing to say, and a
    /// call that answers after the note has gone up takes it back down —
    /// the card must not go on claiming a wait that ended.
    @MainActor
    @Test("a call that answers clears its wait, before or after the note went up")
    func answeringClearsTheWait() {
        let boardID = UUID()
        let (coordinator, _, _) = makeCoordinator(boardID: boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(coordinator, for: boardID)
        let scheduler = ManualScheduler()
        let clock = ManualClock()
        let driver = WorkingIslandDriver(registry: registry, clock: { clock.now }, scheduler: scheduler.schedule)

        let lookup = run(scope: .board(id: boardID, sessionID: "sess-1"))
        driver.runStarted(lookup)
        let id = WorkingIslandDriver.islandID(for: lookup)

        driver.event(lookup, AgentStreamEvent(kind: .toolUse(id: "tu_1", name: "Read", inputJSON: "{}")))
        driver.event(lookup, AgentStreamEvent(kind: .toolResult(toolUseID: "tu_1", text: "ok", isError: false)))
        clock.advance(by: WorkingIslandDriver.waitingThreshold)
        scheduler.fire()
        #expect(coordinator.document[id]?.island?.document?.text.contains("has not answered for") != true,
                "the call answered; its timer has nothing left to report")

        driver.event(lookup, AgentStreamEvent(kind: .toolUse(id: "tu_2", name: "Bash", inputJSON: "{}")))
        clock.advance(by: WorkingIslandDriver.waitingThreshold)
        scheduler.fire()
        #expect(coordinator.document[id]?.island?.document?.text.contains("has not answered for") == true)

        driver.event(lookup, AgentStreamEvent(kind: .toolResult(toolUseID: "tu_2", text: "ok", isError: false)))
        clock.advance(by: WorkingIslandDriver.pushInterval)
        scheduler.fire()
        #expect(coordinator.document[id]?.island?.document?.text.contains("has not answered for") != true,
                "the answer arrived, so the note comes back down")
    }

    // MARK: - The status strip's clock (VOI-101)

    /// The strip says how long the run has been going and how long it has
    /// been silent. Neither number moves on its own, so the driver pushes on
    /// a one-second tick for as long as the run is live — the only clock in
    /// this design, and the reason a card that is genuinely stuck looks
    /// stuck rather than looking finished.
    @MainActor
    @Test("a live run ticks once a second, and the strip's numbers move with it")
    func tickMovesTheStrip() {
        let boardID = UUID()
        let (coordinator, _, _) = makeCoordinator(boardID: boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(coordinator, for: boardID)
        let scheduler = ManualScheduler()
        let clock = ManualClock()
        let driver = WorkingIslandDriver(registry: registry, clock: { clock.now }, scheduler: scheduler.schedule)

        let lookup = run(scope: .board(id: boardID, sessionID: "sess-1"))
        driver.runStarted(lookup)
        let id = WorkingIslandDriver.islandID(for: lookup)
        #expect(scheduler.count(delay: WorkingIslandDriver.tickInterval) == 1,
                "the tick is armed as soon as there is a card to move")

        driver.event(lookup, AgentStreamEvent(kind: .toolUse(
            id: "tu_1", name: "Read", inputJSON: #"{"file_path":"/x/A.swift"}"#
        )))
        clock.advance(by: 7)
        scheduler.fire()

        // VOI-96: the strip is a `RunStatus` now — a progress bar and four
        // counters — but the numbers on it, and the tick that moves them, are
        // exactly the ones VOI-101 put there.
        let text = coordinator.document[id]?.island?.document?.text ?? ""
        #expect(text.contains(#"progress = RunStatus("active", "0:07", "1", "1", "7s")"#))
        #expect(scheduler.count(delay: WorkingIslandDriver.tickInterval) == 1, "the tick re-arms itself")
    }

    /// An event resets the silence counter without waiting for the next tick
    /// — the strip must never claim the run is quiet in the same breath as
    /// showing what it just did.
    @MainActor
    @Test("an event resets 'since last activity' immediately")
    func eventResetsTheSilenceCounter() {
        let boardID = UUID()
        let (coordinator, _, _) = makeCoordinator(boardID: boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(coordinator, for: boardID)
        let scheduler = ManualScheduler()
        let clock = ManualClock()
        let driver = WorkingIslandDriver(registry: registry, clock: { clock.now }, scheduler: scheduler.schedule)

        let lookup = run(scope: .board(id: boardID, sessionID: "sess-1"))
        driver.runStarted(lookup)
        let id = WorkingIslandDriver.islandID(for: lookup)

        clock.advance(by: 30)
        scheduler.fire()
        #expect(coordinator.document[id]?.island?.document?.text.contains(#"RunStatus("active", "0:30", "0", "0", "30s")"#) == true)

        clock.advance(by: 5)
        driver.event(lookup, AgentStreamEvent(kind: .toolUse(id: "tu_1", name: "Read", inputJSON: "{}")))
        #expect(coordinator.document[id]?.island?.document?.text.contains(#"RunStatus("active", "0:35", "1", "0", "0s")"#) == true)
    }

    /// A finished run has nothing left to say, and a card that goes on
    /// counting after the answer landed would overwrite the answer.
    @MainActor
    @Test("a finished run stops ticking")
    func finishedRunStopsTicking() {
        let boardID = UUID()
        let (coordinator, _, sent) = makeCoordinator(boardID: boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(coordinator, for: boardID)
        let scheduler = ManualScheduler()
        let clock = ManualClock()
        let driver = WorkingIslandDriver(registry: registry, clock: { clock.now }, scheduler: scheduler.schedule)

        let lookup = run(scope: .board(id: boardID, sessionID: "sess-1"))
        driver.runStarted(lookup)
        driver.runFinished(lookup, spoken: "found it", failure: nil)

        let sentAfterFinish = sent.collected.count
        clock.advance(by: 60)
        scheduler.fire()
        scheduler.fire()
        #expect(sent.collected.count == sentAfterFinish, "no clock keeps running past the answer")
        #expect(scheduler.count(delay: WorkingIslandDriver.tickInterval) == 0)
    }

    @Test("a run whose scope is .session does nothing")
    @MainActor
    func sessionScopedRunIsANoOp() {
        let boardID = UUID()
        let (coordinator, events, sent) = makeCoordinator(boardID: boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(coordinator, for: boardID)
        let driver = WorkingIslandDriver(registry: registry)

        // Baseline after `open` seeds the board's catalog islands (Sketch,
        // Activity) — the driver must add nothing to either collector past
        // this, not that the collectors are empty outright.
        let journalBaseline = events.collected.count
        let sentBaseline = sent.collected.count

        let lookup = run(scope: .session(id: "sess-1"))
        driver.runStarted(lookup)
        driver.event(lookup, AgentStreamEvent(kind: .toolUse(id: "1", name: "Read", inputJSON: "{}")))
        driver.runFinished(lookup, spoken: "done", failure: nil)

        #expect(events.collected.count == journalBaseline)
        #expect(sent.collected.count == sentBaseline)
        #expect(coordinator.document[WorkingIslandDriver.islandID(for: lookup)] == nil)
    }
}

// MARK: - VOI-103: a board's activity survives quit and relaunch

/// The `BoardActivityLedger` a test uses instead of SQLite. Deliberately the
/// real protocol rather than a spy on the driver: what has to be proved is
/// that the facts the driver writes are enough to rebuild the card, and a
/// spy would only prove that some method was called.
///
/// Internal, not private: `SessionManagerLookupTests` restores from one too,
/// and two copies of an in-memory ledger is two things to keep in step.
final class InMemoryBoardActivity: BoardActivityLedger, @unchecked Sendable {
    private let lock = NSLock()
    private var rows: [ActivityAppend] = []
    /// How many times `record` was called — the number that says whether the
    /// writes are batched or one per event.
    private(set) var batches = 0
    /// Set to make every write throw, so the failure path can be exercised.
    var failing = false

    func record(_ appends: [ActivityAppend]) throws {
        lock.lock(); defer { lock.unlock() }
        if failing { throw CocoaError(.fileWriteUnknown) }
        batches += 1
        rows.append(contentsOf: appends)
        // The real ledger's per-run cap, applied the same way: the newest
        // `maxSteps` calls, and nothing left behind about the rest.
        for runID in Set(appends.compactMap { append -> UUID? in
            if case .toolUse = append.fact { return append.runID } else { return nil }
        }) {
            let calls = rows.filter { $0.runID == runID }.compactMap { row -> String? in
                if case let .toolUse(id, _, _, _, _) = row.fact { return id.isEmpty ? nil : id } else { return nil }
            }
            guard calls.count > WorkingDocumentBuilder.maxSteps else { continue }
            let dropped = Set(calls.prefix(calls.count - WorkingDocumentBuilder.maxSteps))
            rows.removeAll { $0.runID == runID && ($0.fact.toolUseID.map(dropped.contains) ?? false) }
        }
    }

    func runs(boardID: UUID) throws -> [ActivityRun] {
        lock.lock(); defer { lock.unlock() }
        var out: [ActivityRun] = []
        for row in rows where row.boardID == boardID {
            switch row.fact {
            case let .runStarted(brief, verb, cwd, _, _, _):
                guard !out.contains(where: { $0.runID == row.runID }) else { continue }
                out.append(ActivityRun(runID: row.runID, boardID: boardID, sessionID: row.sessionID,
                                       islandID: row.islandID, brief: brief,
                                       verb: LookupVerb(rawValue: verb) ?? .claude, cwd: cwd,
                                       startedAt: row.at, lastAt: row.at, rule: nil, outcome: ""))
            case let .runEnded(rule, text):
                guard let index = out.firstIndex(where: { $0.runID == row.runID }) else { continue }
                let old = out[index]
                out[index] = ActivityRun(runID: old.runID, boardID: old.boardID, sessionID: old.sessionID,
                                         islandID: old.islandID, brief: old.brief, verb: old.verb,
                                         cwd: old.cwd, startedAt: old.startedAt, lastAt: row.at,
                                         rule: rule, outcome: text)
            default:
                guard let index = out.firstIndex(where: { $0.runID == row.runID }) else { continue }
                let old = out[index]
                out[index] = ActivityRun(runID: old.runID, boardID: old.boardID, sessionID: old.sessionID,
                                         islandID: old.islandID, brief: old.brief, verb: old.verb,
                                         cwd: old.cwd, startedAt: old.startedAt, lastAt: row.at,
                                         rule: old.rule, outcome: old.outcome)
            }
        }
        return out
    }

    func events(runID: UUID) throws -> [ActivityRecord] {
        lock.lock(); defer { lock.unlock() }
        return rows.filter { $0.runID == runID }
            .map { ActivityRecord(runID: $0.runID, islandID: $0.islandID, at: $0.at, fact: $0.fact) }
    }

    func purge(boardID: UUID) throws {
        lock.lock(); defer { lock.unlock() }
        rows.removeAll { $0.boardID == boardID }
    }

    var facts: [ActivityFact] {
        lock.lock(); defer { lock.unlock() }
        return rows.map(\.fact)
    }
}

/// `ActivityRecorder` writes on a queue of its own; a test has to wait for
/// it. `drain()` is that wait, and it is a `sync` on the recorder's own
/// serial queue rather than a sleep — a sleep is how this suite would start
/// failing on a loaded machine and pass on a quiet one.
private extension ActivityRecorder {
    func settle() { drain() }
}

@MainActor
@Suite("WorkingIslandDriver — activity ledger (VOI-103)")
struct WorkingIslandDriverActivityTests {

    /// `CanvasCoordinatorRegistry` holds coordinators WEAKLY — a board's
    /// coordinator dies with its view. So every test here binds the one it
    /// made and keeps it alive to the last line: discard it and the driver
    /// correctly finds no board to mint onto, and the test measures nothing.
    private func harness(boardID: UUID)
        -> (BoardCanvasCoordinator, CanvasCoordinatorRegistry, InMemoryBoardActivity, ActivityRecorder) {
        let (coordinator, _, _) = makeCoordinator(boardID: boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(coordinator, for: boardID)
        let ledger = InMemoryBoardActivity()
        return (coordinator, registry, ledger, ActivityRecorder(ledger: ledger))
    }

    @Test("the run's start is recorded the moment the island is minted")
    func recordsTheStart() {
        let boardID = UUID()
        let (alive, registry, ledger, recorder) = harness(boardID: boardID)
        let driver = WorkingIslandDriver(registry: registry, activity: recorder)

        let lookup = run(brief: "why does IslandPlacer fall back?",
                         scope: .board(id: boardID, sessionID: "sess-1"))
        driver.runStarted(lookup)
        recorder.settle()

        #expect(ledger.facts == [
            .runStarted(brief: "why does IslandPlacer fall back?", verb: "claude", cwd: "/repo",
                        parentIslandID: nil, parentRule: "none")
        ])
        withExtendedLifetime(alive) {}
    }

    @Test("the facts recorded are what the card RENDERS — the title the builder computed, not the raw input")
    func recordsRenderedFacts() {
        let boardID = UUID()
        let (alive, registry, ledger, recorder) = harness(boardID: boardID)
        let scheduler = ManualScheduler()
        let clock = ManualClock()
        let driver = WorkingIslandDriver(registry: registry, activity: recorder,
                                         clock: { clock.now }, scheduler: scheduler.schedule)

        let lookup = run(scope: .board(id: boardID, sessionID: "sess-1"))
        driver.runStarted(lookup)
        driver.event(lookup, AgentStreamEvent(kind: .text(text: "It forks when the transcript is small.")))
        clock.advance(by: 1)
        driver.event(lookup, AgentStreamEvent(kind: .toolUse(
            id: "t1", name: "Read", inputJSON: #"{"file_path":"Sources/CanvasCore/Lookup/LookupRunner.swift"}"#)))
        clock.advance(by: 1)
        driver.event(lookup, AgentStreamEvent(kind: .toolResult(toolUseID: "t1", text: "ok", isError: false)))
        recorder.settle()

        let facts = ledger.facts
        #expect(facts.count == 4)
        guard facts.count == 4 else { return }
        guard case let .toolUse(id, title, tool, preview, path) = facts[2] else {
            Issue.record("expected a toolUse fact, got \(facts[2])"); return
        }
        #expect(id == "t1")
        // d4b35f54 (hand run v46): the tool's name is never printed after the title.
        #expect(tool == "")
        #expect(!title.isEmpty)
        #expect(preview.contains("LookupRunner.swift"))
        #expect(path == "Sources/CanvasCore/Lookup/LookupRunner.swift",
                "the path rides along so a restored card's file count is not zero")
        #expect(facts[1] == .assistantText("It forks when the transcript is small."))
        if case let .toolResult(resultID, _, isError) = facts[3] {
            #expect(resultID == "t1")
            #expect(!isError)
        } else {
            Issue.record("expected a toolResult fact, got \(facts[3])")
        }
        withExtendedLifetime(alive) {}
    }

    /// The measurement the brief asks for, taken here rather than asserted
    /// in prose: forty events inside one push interval must not be forty
    /// SQLite transactions.
    @Test("writes are batched behind the push throttle — 40 events in one interval, not 40 writes")
    func writesAreBatched() {
        let boardID = UUID()
        let (alive, registry, ledger, recorder) = harness(boardID: boardID)
        let scheduler = ManualScheduler()
        let clock = ManualClock()
        let driver = WorkingIslandDriver(registry: registry, activity: recorder,
                                         clock: { clock.now }, scheduler: scheduler.schedule)

        let lookup = run(scope: .board(id: boardID, sessionID: "sess-1"))
        driver.runStarted(lookup)          // one batch: the start, flushed at once
        recorder.settle()
        let afterStart = ledger.batches

        // Forty events with the clock standing still: the first pushes (the
        // interval is infinite before the first push), the other thirty-nine
        // ride the trailing push.
        for n in 0..<40 {
            driver.event(lookup, AgentStreamEvent(kind: .toolUse(id: "t\(n)", name: "Read", inputJSON: "{}")))
        }
        scheduler.fire()
        recorder.settle()

        #expect(ledger.batches - afterStart <= 3,
                "40 events landed in \(ledger.batches - afterStart) writes, not 40")
        #expect(ledger.facts.count == 41)
        withExtendedLifetime(alive) {}
    }

    @Test("how the run ended is recorded even when its board has closed")
    func recordsTheEndWithNoBoard() {
        let boardID = UUID()
        let (alive, registry, ledger, recorder) = harness(boardID: boardID)
        let driver = WorkingIslandDriver(registry: registry, activity: recorder)

        var lookup = run(scope: .board(id: boardID, sessionID: "sess-1"))
        driver.runStarted(lookup)
        registry.unregister(boardID)
        lookup.state = .failed("it went quiet for 120 seconds")
        driver.runFinished(lookup, spoken: nil, failure: "it went quiet for 120 seconds")
        recorder.settle()

        #expect(ledger.facts.last == .runEnded(rule: "idle", text: "it went quiet for 120 seconds"),
                "VOI-98's own vocabulary: quiet is not failed")
        withExtendedLifetime(alive) {}
    }

    @Test("an answered run records rule=answered with what was spoken")
    func recordsAnsweredRule() {
        let boardID = UUID()
        let (alive, registry, ledger, recorder) = harness(boardID: boardID)
        let driver = WorkingIslandDriver(registry: registry, activity: recorder)

        var lookup = run(scope: .board(id: boardID, sessionID: "sess-1"))
        driver.runStarted(lookup)
        lookup.state = .answered(LookupAnswer(spoken: "It forks.", detail: "It forks."))
        driver.runFinished(lookup, spoken: "It forks.", failure: nil)
        recorder.settle()

        #expect(ledger.facts.last == .runEnded(rule: "answered", text: "It forks."))
        withExtendedLifetime(alive) {}
    }

    // MARK: - Restore

    /// The whole ticket, in one test: a run streams, Canvas goes away before
    /// it ends, and the island comes back saying what it had done and why it
    /// stopped — rather than frozen on the mint with no note that it ended.
    @Test("an interrupted run restores its trail, its found-so-far, and an error status saying Canvas quit")
    func restoresAnInterruptedRun() throws {
        let boardID = UUID()
        let (first, firstRegistry, ledger, recorder) = harness(boardID: boardID)
        let clock = ManualClock()
        let scheduler = ManualScheduler()
        let driver = WorkingIslandDriver(registry: firstRegistry, activity: recorder,
                                         clock: { clock.now }, scheduler: scheduler.schedule)

        let lookup = run(brief: "why does the lookup lane fork?",
                         scope: .board(id: boardID, sessionID: "sess-1"))
        driver.runStarted(lookup)
        driver.event(lookup, AgentStreamEvent(kind: .text(text: "It forks when the parent transcript is small.")))
        clock.advance(by: 1)
        driver.event(lookup, AgentStreamEvent(kind: .toolUse(
            id: "t1", name: "Read", inputJSON: #"{"file_path":"Sources/CanvasCore/Lookup/LookupRunner.swift"}"#)))
        clock.advance(by: 1)
        driver.event(lookup, AgentStreamEvent(kind: .toolResult(toolUseID: "t1", text: "547 lines", isError: false)))
        scheduler.fire()
        recorder.settle()
        // …and Canvas quits. Nothing calls `runFinished`.
        let islandID = WorkingIslandDriver.islandID(for: lookup)
        #expect(first.document[islandID]?.island?.document?.status == .streaming)

        // The next launch: journal replay has put the island back at its mint,
        // and a NEW driver over the same ledger fills in what happened.
        let (relaunched, registry, _, _) = harness(boardID: boardID)
        _ = relaunched.mintIsland(
            id: islandID, type: "openui", title: WorkingIslandDriver.title(for: lookup.brief),
            document: IslandDocument(text: "root = Card([header])", source: .activity(runID: lookup.id)),
            parentIslandID: nil
        )
        let restorer = WorkingIslandDriver(registry: registry, activity: recorder)

        let result = restorer.restore(boardID: boardID)

        #expect(result == (runs: 1, interrupted: 1))
        let document = try #require(relaunched.document[islandID]?.island?.document)
        #expect(document.status == .failed(reason: WorkingIslandDriver.quitReason))
        #expect(document.text.contains(#"RunStatus("error""#),
                "the strip says the run ended badly, not that it is still active")
        #expect(document.text.contains(WorkingIslandDriver.quitReason))
        #expect(document.text.contains("It forks when the parent transcript is small."),
                "found-so-far is seeded from the ledger")
        #expect(document.text.contains("TimelineStep"), "the trail is back")
        #expect(document.text.contains("547 lines"), "and so is what each call returned")
        withExtendedLifetime(first) {}
    }

    @Test("a finished run is not re-rendered — its journaled document already replays")
    func doesNotDoubleRenderAFinishedRun() {
        let boardID = UUID()
        let (coordinator, registry, ledger, recorder) = harness(boardID: boardID)
        let driver = WorkingIslandDriver(registry: registry, activity: recorder)

        var lookup = run(scope: .board(id: boardID, sessionID: "sess-1"))
        driver.runStarted(lookup)
        driver.event(lookup, AgentStreamEvent(kind: .toolUse(id: "t1", name: "Read", inputJSON: "{}")))
        lookup.state = .answered(LookupAnswer(spoken: "It forks.", detail: "It forks."))
        driver.runFinished(lookup, spoken: "It forks.", failure: nil)
        recorder.settle()

        let islandID = WorkingIslandDriver.islandID(for: lookup)
        let finished = coordinator.document[islandID]?.island?.document
        #expect(finished?.status == .complete)
        _ = ledger

        let result = driver.restore(boardID: boardID)

        #expect(result == (runs: 0, interrupted: 0))
        #expect(coordinator.document[islandID]?.island?.document == finished,
                "not one byte of the journaled final document changed")
    }

    @Test("a restore is journaled, so the next launch replays it instead of rebuilding it again")
    func restoreIsSelfLimiting() {
        let boardID = UUID()
        let (alive, firstRegistry, _, recorder) = harness(boardID: boardID)
        let driver = WorkingIslandDriver(registry: firstRegistry, activity: recorder)
        let lookup = run(scope: .board(id: boardID, sessionID: "sess-1"))
        driver.runStarted(lookup)
        recorder.settle()

        let (relaunched, registry, _, _) = harness(boardID: boardID)
        let islandID = WorkingIslandDriver.islandID(for: lookup)
        _ = relaunched.mintIsland(
            id: islandID, type: "openui", title: "Working",
            document: IslandDocument(text: "root = Card([header])", source: .activity(runID: lookup.id)),
            parentIslandID: nil
        )
        let restorer = WorkingIslandDriver(registry: registry, activity: recorder)

        #expect(restorer.restore(boardID: boardID) == (runs: 1, interrupted: 1))
        #expect(restorer.restore(boardID: boardID) == (runs: 0, interrupted: 0))
        withExtendedLifetime(alive) {}
    }

    @Test("an island the person deleted is not put back")
    func deletedIslandStaysDeleted() {
        let boardID = UUID()
        let (alive, firstRegistry, _, recorder) = harness(boardID: boardID)
        let driver = WorkingIslandDriver(registry: firstRegistry, activity: recorder)
        let lookup = run(scope: .board(id: boardID, sessionID: "sess-1"))
        driver.runStarted(lookup)
        recorder.settle()

        let (relaunched, registry, _, _) = harness(boardID: boardID)
        let restorer = WorkingIslandDriver(registry: registry, activity: recorder)

        #expect(restorer.restore(boardID: boardID) == (runs: 0, interrupted: 0))
        #expect(relaunched.document[WorkingIslandDriver.islandID(for: lookup)] == nil)
        withExtendedLifetime(alive) {}
    }

    @Test("the restore traces what it did, so a launch can be read back from the log")
    func restoreTraces() throws {
        let boardID = UUID()
        let (alive, firstRegistry, _, recorder) = harness(boardID: boardID)
        let driver = WorkingIslandDriver(registry: firstRegistry, activity: recorder)
        let lookup = run(scope: .board(id: boardID, sessionID: "sess-1"))
        driver.runStarted(lookup)
        recorder.settle()

        let (relaunched, registry, _, _) = harness(boardID: boardID)
        _ = relaunched.mintIsland(
            id: WorkingIslandDriver.islandID(for: lookup), type: "openui", title: "Working",
            document: IslandDocument(text: "root = Card([header])", source: .activity(runID: lookup.id)),
            parentIslandID: nil
        )
        let trace = TraceLog()
        WorkingIslandDriver(registry: registry, activity: recorder, trace: { trace.accept($0) })
            .restore(boardID: boardID)

        let line = try #require(trace.lines.first { $0.hasPrefix("activity restored") })
        #expect(line.contains("runs=1"))
        #expect(line.contains("interrupted=1"))
        withExtendedLifetime(alive) {}
    }
}
