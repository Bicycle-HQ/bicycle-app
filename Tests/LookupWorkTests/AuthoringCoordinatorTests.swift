import Foundation
import Testing
@testable import Base
@testable import Runtime
@testable import KnowledgeBase
@testable import Stage
@testable import Compose
@testable import TestSupport

// VOI-28, the generative-UI ticket — T10: the authoring coordinator.
//
// Same harness shape as `WorkingIslandDriverTests` (a coordinator built with
// an in-memory journal collector and a `(islandID, message)` collector
// standing in for the page transport, registered under a board id), plus a
// fake runner in place of `AuthoringRunner.run` — no live provider call in
// any test, per the standing ruling.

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

    /// How many `setDocument` messages one island's page has been sent —
    /// the observable proxy for "how many times did the coordinator push".
    func documentPushes(for islandID: String) -> Int {
        collected.filter { row in
            guard row.id == islandID, case .setDocument = row.message else { return false }
            return true
        }.count
    }
}

/// A sink for the coordinator's own narration. Locked rather than
/// main-actor-isolated because `trace` is a `@Sendable` closure.
private final class TraceLog: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []

    func append(_ line: String) {
        lock.lock()
        lines.append(line)
        lock.unlock()
    }

    var collected: [String] {
        lock.lock()
        defer { lock.unlock() }
        return lines
    }
}

/// The requests the fake runner was handed. Locked for the same reason
/// `TraceLog` is: `AuthoringCoordinator.Runner` is a `@Sendable` closure.
private final class RequestLog: @unchecked Sendable {
    private let lock = NSLock()
    private var requests: [AuthoringRunner.Request] = []

    func append(_ request: AuthoringRunner.Request) {
        lock.lock()
        requests.append(request)
        lock.unlock()
    }

    var collected: [AuthoringRunner.Request] {
        lock.lock()
        defer { lock.unlock() }
        return requests
    }
}

private final class NeverFiresClock: DeltaCoalescerClock, @unchecked Sendable {
    func now() async -> TimeInterval { 0 }
    func scheduleFlush(deadline: TimeInterval, action: @escaping @Sendable () async -> Void) async {}
}

/// A scheduler the test drives by hand — never a real timer, so no test in
/// this suite sleeps (the VOI-30 rule).
@MainActor
private final class ManualScheduler {
    private(set) var pending: [@MainActor () -> Void] = []

    func schedule(_ delay: TimeInterval, _ action: @escaping @MainActor () -> Void) {
        pending.append(action)
    }

    func fire() {
        let actions = pending
        pending.removeAll()
        for action in actions { action() }
    }
}

@MainActor
private final class ManualClock {
    private(set) var now = Date(timeIntervalSince1970: 1_800_000_000)
    func advance(by interval: TimeInterval) { now = now.addingTimeInterval(interval) }
}

@MainActor
private func makeCoordinator(boardID: UUID) -> (BoardCanvasCoordinator, EventLog, SentLog) {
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

private let credential = VoiceCredential(kind: .chatGPTSubscription, token: "")

/// A runner that emits `chunks` — yielding between each, so the coordinator's
/// main-actor ingest actually runs while the "call" is still in flight — and
/// then finishes with `result`.
private func fakeRunner(
    chunks: [String], result: Result<AuthoringRunner.Outcome, AuthoringRunner.Failure>
) -> AuthoringCoordinator.Runner {
    { _, _, _, onChunk in
        for chunk in chunks {
            onChunk(chunk)
            await Task.yield()
            await Task.yield()
        }
        return result
    }
}

/// What the author asked the board's agent, and about which board (VOI-132).
@MainActor
private final class AskLog {
    private(set) var calls: [(board: UUID, question: String)] = []
    func append(_ board: UUID, _ question: String) { calls.append((board, question)) }
}

/// Every request the runner was given, so a test can read the second pass's
/// prompt rather than only count that there was one.
@MainActor
private final class CallLog {
    private(set) var requests: [AuthoringRunner.Request] = []
    /// Returns which pass this is, one-based, so a fake runner can answer
    /// differently the second time without keeping a counter of its own.
    @discardableResult
    func append(_ request: AuthoringRunner.Request) -> Int {
        requests.append(request)
        return requests.count
    }
}

@Suite("AuthoringCoordinator")
struct AuthoringCoordinatorTests {

    private static let outcome = AuthoringRunner.Outcome(
        text: "root = Card([h])\nh = CardHeader(\"Cold start\", \"Why it is slow\")",
        spoken: "The explanation is on the canvas.",
        stopReason: "end_turn"
    )

    @Test("an answered companion lands voice prose and replay states without another model call")
    @MainActor
    func answeredCompanionHasOneAnswerOwner() async throws {
        let boardID = UUID()
        let (coordinator, _, _) = makeCoordinator(boardID: boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(coordinator, for: boardID)
        let calls = CallLog()
        let subject = AuthoringCoordinator(registry: registry, credential: { credential },
            systemPrompt: "SYSTEM", model: { "author" }, enabled: { true },
            runner: { request, _, _, _ in
                await calls.append(request)
                return .failure(.transport("A completed answer must not be rewritten."))
            })
        let form = try #require(ExampleForm.parse([
            "things": [["id": "a", "label": "A"], ["id": "b", "label": "B"]],
            "holders": [["id": "row", "label": "Front first", "holds": ["a", "b"]]],
            "steps": [["title": "Move B", "do": [["op": "put", "thing": "b", "into": "row", "at": "front"]]]]
        ]))
        var instructions = AuthorInstructions()
        instructions.companionOf = "chosen-whiteboard"
        var record = try #require(form.lowered().record)
        record.alternatives = [.init(id: "move-a", asks: "What if A moves to the front?")]
        instructions.exampleRecord = record
        instructions.sections = ["why", "questions"]
        let spoken = "B moves ahead of A."
        let job = try #require(subject.author(boardID: boardID,
            source: .voiceTurn(question: "What moved?", outline: spoken, context: .init()),
            title: "The same example", parentIslandID: nil, anchor: nil, instructions: instructions))
        await subject.wait(for: job.id)
        #expect(calls.requests.isEmpty)
        let document = try #require(coordinator.document[job.islandID]?.island?.document)
        #expect(document.status == .complete)
        #expect(document.text.contains("Prose(" + OpenUILang.string(spoken) + ")"))
        #expect(document.text.contains("Front first: B, A"))
    }

    /// The whole point of the task, in one test: a job becomes an island on a
    /// labelled arrow from the island it answers, streams, and lands once.
    @Test("a job mints an island on a labelled edge from its parent, streams, and journals one completion")
    @MainActor
    func authorsAnIsland() async {
        let boardID = UUID()
        let (coordinator, events, _) = makeCoordinator(boardID: boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(coordinator, for: boardID)

        _ = coordinator.mintIsland(
            id: "question-1", type: "openui", title: "Question",
            document: IslandDocument(source: .authored(jobID: UUID(), model: "m")), parentIslandID: nil
        )

        var completed: [(AuthoringCoordinator.Job, AuthoringRunner.Outcome)] = []
        let subject = AuthoringCoordinator(
            registry: registry,
            credential: { credential },
            systemPrompt: "SYSTEM",
            model: { "claude-sonnet-5" },
            enabled: { true },
            runner: fakeRunner(chunks: ["root = ", "Card([h])\n", "h = CardHeader(...)"],
                               result: .success(Self.outcome))
        )
        let outcomes = IslandOutcomeSpy(observing: subject)
        defer { withExtendedLifetime(outcomes) {} }
        outcomes.onComplete = { job, outcome in completed.append((job, outcome)) }

        let journalBefore = events.collected.count
        let job = subject.author(
            boardID: boardID, source: .lookup(brief: "why does it start cold?", detail: "the model loads", facts: "[]", terms: []),
            title: "Why does it start cold?", parentIslandID: "question-1", anchor: nil
        )
        #expect(job != nil)
        let islandID = "answer-\(job!.id.uuidString.lowercased())"

        // Minted with its parent, and linked by an edge naming the question.
        #expect(coordinator.document[islandID] != nil)
        #expect(coordinator.document[islandID]?.island?.document?.parentIslandID == "question-1")
        #expect(coordinator.conversationEdges().contains {
            $0.id == "edge-question-1-\(islandID)" && $0.edge?.edgeLabel == "Why does it start cold?"
        })

        await subject.wait(for: job!.id)

        // Exactly one journaled write past the mint and the edge: the
        // completion. A stream that journalled per chunk would be four.
        let journalAfterMint = journalBefore + 2   // create island, create edge
        #expect(events.collected.count == journalAfterMint + 1,
                "expected one journaled completion, got \(events.collected.count - journalAfterMint)")

        let document = coordinator.document[islandID]?.island?.document
        #expect(document?.text == """
        root = Card([h])
        h = CardHeader("Cold start", "Why it is slow")
        """,
                "the completion carries the clean document, not the raw stream buffer — and VOI-102's spoken footer is on the end of it")
        #expect(document?.status == .complete)
        #expect(document?.spoken == Self.outcome.spoken)
        #expect(completed.count == 1)
        #expect(completed.first?.1 == Self.outcome)
        #expect(subject.jobs.first?.state == .complete(spoken: Self.outcome.spoken))
    }

    /// The brief's own coalescing rule, made observable: `updateDocument`
    /// re-derives the board's conversation edges on every call, so a push per
    /// streaming token would run `syncIslands` per token.
    @Test("many chunks inside one push interval produce one unjournaled push, not one per chunk")
    @MainActor
    func chunksCoalesceIntoOnePush() async {
        let boardID = UUID()
        let (coordinator, _, sent) = makeCoordinator(boardID: boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(coordinator, for: boardID)

        let scheduler = ManualScheduler()
        let clock = ManualClock()
        let subject = AuthoringCoordinator(
            registry: registry,
            credential: { credential },
            systemPrompt: "SYSTEM",
            model: { "claude-sonnet-5" },
            enabled: { true },
            runner: fakeRunner(chunks: ["a", "b", "c", "d", "e"], result: .success(Self.outcome)),
            clock: { clock.now },
            scheduler: scheduler.schedule
        )

        let job = subject.author(
            boardID: boardID, source: .lookup(brief: "b", detail: "d", facts: "[]", terms: []),
            title: "Five chunks", parentIslandID: nil, anchor: nil
        )
        #expect(job != nil)
        let islandID = "answer-\(job!.id.uuidString.lowercased())"

        // Bring the page into existence, exactly the way the working-island
        // suite primes the transport stand-in.
        coordinator.host(for: islandID).handle(inbound: .unknown(type: "ready", raw: Data()))
        let baseline = sent.documentPushes(for: islandID)

        await subject.wait(for: job!.id)

        // One immediate push for the first chunk, one journaled completion
        // push — and NOT one per chunk. The clock never advanced, so chunks
        // two through five all rode the same scheduled trailing push.
        #expect(sent.documentPushes(for: islandID) - baseline == 2,
                "five chunks should coalesce; saw \(sent.documentPushes(for: islandID) - baseline) pushes")
        #expect(scheduler.pending.count == 1,
                "at most one trailing push may ever be in flight for a job")
    }

    @Test("a runner that fails marks the document failed and leaves the interrupted card behind")
    @MainActor
    func failedRunMarksTheDocument() async {
        let boardID = UUID()
        let (coordinator, _, _) = makeCoordinator(boardID: boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(coordinator, for: boardID)

        var failures: [(AuthoringCoordinator.Job, String)] = []
        let subject = AuthoringCoordinator(
            registry: registry,
            credential: { credential },
            systemPrompt: "SYSTEM",
            model: { "claude-sonnet-5" },
            enabled: { true },
            runner: fakeRunner(chunks: [], result: .failure(.http(status: 429, body: "slow down")))
        )
        let outcomes = IslandOutcomeSpy(observing: subject)
        defer { withExtendedLifetime(outcomes) {} }
        outcomes.onFailed = { job, reason in failures.append((job, reason)) }

        let job = subject.author(
            boardID: boardID, source: .lookup(brief: "b", detail: "d", facts: "[]", terms: []),
            title: "Doomed", parentIslandID: nil, anchor: nil
        )
        #expect(job != nil)
        await subject.wait(for: job!.id)

        let document = coordinator.document["answer-\(job!.id.uuidString.lowercased())"]?.island?.document
        #expect(document?.text == IslandDocument.interruptedText,
                "a failure with nothing streamed leaves the interrupted card, not a blank island")
        if case let .failed(reason)? = document?.status {
            #expect(reason.contains("429"))
        } else {
            Issue.record("expected .failed, got \(String(describing: document?.status))")
        }
        #expect(failures.count == 1)
    }

    @Test("switched off, authoring returns nil and puts nothing on the board")
    @MainActor
    func disabledMintsNothing() {
        let boardID = UUID()
        let (coordinator, events, _) = makeCoordinator(boardID: boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(coordinator, for: boardID)

        let subject = AuthoringCoordinator(
            registry: registry,
            credential: { credential },
            systemPrompt: "SYSTEM",
            model: { "claude-sonnet-5" },
            enabled: { false },
            runner: fakeRunner(chunks: ["a"], result: .success(Self.outcome))
        )

        let baseline = events.collected.count
        let job = subject.author(
            boardID: boardID, source: .lookup(brief: "b", detail: "d", facts: "[]", terms: []),
            title: "Not written", parentIslandID: nil, anchor: nil
        )

        #expect(job == nil)
        #expect(subject.jobs.isEmpty)
        #expect(events.collected.count == baseline, "nothing may be journaled when authoring is off")
        #expect(coordinator.conversationIslands().isEmpty)
    }

    @Test("with no credential, authoring returns nil rather than minting an island that can never fill")
    @MainActor
    func noCredentialMintsNothing() {
        let boardID = UUID()
        let (coordinator, _, _) = makeCoordinator(boardID: boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(coordinator, for: boardID)

        let subject = AuthoringCoordinator(
            registry: registry,
            credential: { nil },
            systemPrompt: "SYSTEM",
            model: { "claude-sonnet-5" },
            enabled: { true },
            runner: fakeRunner(chunks: [], result: .success(Self.outcome))
        )

        #expect(subject.author(boardID: boardID, source: .lookup(brief: "b", detail: "d", facts: "[]", terms: []),
                               title: "No key", parentIslandID: nil, anchor: nil) == nil)
        #expect(coordinator.conversationIslands().isEmpty)
    }

    // MARK: - Authoring INTO the working island (the owner's "merge them")

    /// The fold a look-up's working island hands over, in the shape
    /// `WorkingDocumentBuilder.renderFolded` produces it.
    private static let fold: (statements: [String], rootID: String) = (
        statements: [
            #"w_c1 = TimelineStep("w_c1", "Reading LookupRunner.swift", "Read", "done", "now", "", "#
                + #""Reading LookupRunner.swift", "{}", "")"#,
            "w_timeline = Timeline([w_c1])",
            #"w_worked = AccordionItem("w_worked", "How I explored it · 1 tool call, 1 file, 0:48", [w_timeline])"#,
            "w_fold = Accordion([w_worked])",
        ],
        rootID: "w_fold"
    )

    /// The owner's ruling, 2026-09-07 evening: "Merge them." No second
    /// island, no second arrow — the answer is written INTO the island that
    /// was already showing the work.
    @Test("targeting an existing island writes into it, minting no island and drawing no arrow")
    @MainActor
    func authorsIntoAnExistingIsland() async {
        let boardID = UUID()
        let (coordinator, events, _) = makeCoordinator(boardID: boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(coordinator, for: boardID)

        _ = coordinator.mintIsland(
            id: "working-1", type: "openui", title: "Working: why is VOI-55 stubbed?",
            document: IslandDocument(source: .activity(runID: UUID())), parentIslandID: nil
        )

        let subject = AuthoringCoordinator(
            registry: registry, credential: { credential }, systemPrompt: "SYSTEM",
            model: { "claude-sonnet-5" }, enabled: { true },
            runner: fakeRunner(chunks: [], result: .success(AuthoringRunner.Outcome(
                text: "root = Card([header])\nheader = CardHeader(\"VOI-55 is a walking skeleton\", \"Two seams are stubs\")",
                spoken: "It is on the canvas.", stopReason: "end_turn"
            )))
        )
        subject.trace = { _ in }

        let before = events.collected.count
        let job = subject.author(
            boardID: boardID, source: .lookup(brief: "why is VOI-55 stubbed?", detail: "d", facts: "[]", terms: []),
            title: "why is VOI-55 stubbed?", parentIslandID: nil, anchor: nil,
            into: "working-1", fold: Self.fold
        )
        #expect(job?.islandID == "working-1")
        #expect(coordinator.conversationIslands().count == 1, "no second island")
        #expect(coordinator.conversationEdges().isEmpty, "no second arrow — the working island already has one")

        await subject.wait(for: job!.id)

        // One journaled write in the whole job: the completion. Minting and
        // the edge are what the other two would have been.
        #expect(events.collected.count == before + 1)

        let island = coordinator.document["working-1"]
        let text = island?.island?.document?.text ?? ""
        #expect(text.split(separator: "\n").first == "root = Card([header, w_fold])",
                "the answer leads and the fold sits under it (a043afbe)")
        #expect(text.contains(
            #"w_worked = AccordionItem("w_worked", "How I explored it · 1 tool call, 1 file, 0:48", [w_timeline])"#
        ))
        #expect(island?.island?.document?.status == .complete)
        // And the island is now named by its answer, not "Working: …".
        #expect(island?.label == "VOI-55 is a walking skeleton")
    }

    // MARK: - VOI-132: no spoken footer, and one question back to the agent

    /// VOI-102 wrote the spoken sentence onto the card as well, because the
    /// sentence evaporated and the card did not. VOI-132 takes it off again:
    /// the island is read WHILE the sentence is spoken, so printing it is the
    /// answer said twice in the same second.
    @Test("a landed document carries no spoken footer")
    @MainActor
    func noSpokenFooterOnALandedDocument() async {
        let boardID = UUID()
        let (coordinator, _, _) = makeCoordinator(boardID: boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(coordinator, for: boardID)

        let subject = AuthoringCoordinator(
            registry: registry, credential: { credential }, systemPrompt: "SYSTEM",
            model: { "claude-sonnet-5" }, enabled: { true },
            runner: fakeRunner(chunks: [], result: .success(Self.outcome))
        )
        let job = subject.author(boardID: boardID,
                                 source: .lookup(brief: "b", detail: "d", facts: "[]", terms: []),
                                 title: "T", parentIslandID: nil, anchor: nil)
        await subject.wait(for: job!.id)

        let text = coordinator.document[job!.islandID]?.island?.document?.text ?? ""
        #expect(text == Self.outcome.text, "the model's document, and nothing appended to it")
        #expect(!text.contains("spokenAloudFooter"))
        #expect(!text.contains("Said aloud"))
        // The sentence is still kept on the document, for the voice and the
        // record. It is just not a block.
        #expect(coordinator.document[job!.islandID]?.island?.document?.spoken == Self.outcome.spoken)
    }

    /// VOI-133: two things a model is told not to do and sometimes does —
    /// numbered step titles, and a spoken line carrying a number the report
    /// never gave — are corrected before the document is published.
    @Test("a numbered step title is stripped and an invented number in the spoken line falls back to the claim")
    @MainActor
    func guardsStepsAndSpokenBeforePublishing() async {
        let boardID = UUID()
        let (coordinator, _, _) = makeCoordinator(boardID: boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(coordinator, for: boardID)

        let outcome = AuthoringRunner.Outcome(
            text: "root = Card([s])\ns = Steps([s1])\ns1 = StepsItem(\"1. mic\", \"x\")",
            spoken: "it is 50x faster", stopReason: "end_turn"
        )
        let traces = TraceLog()
        var completed: [AuthoringRunner.Outcome] = []
        let subject = AuthoringCoordinator(
            registry: registry, credential: { credential }, systemPrompt: "SYSTEM",
            model: { "claude-sonnet-5" }, enabled: { true },
            runner: fakeRunner(chunks: [], result: .success(outcome))
        )
        subject.trace = { traces.append($0) }
        let outcomes = IslandOutcomeSpy(observing: subject)
        defer { withExtendedLifetime(outcomes) {} }
        outcomes.onComplete = { _, outcome in completed.append(outcome) }

        let units = [LookupUnit(kind: .claim, title: "What it is", body: "Canvas hears you on device.")]
        let job = subject.author(
            boardID: boardID,
            source: .lookup(brief: "how does it work?", detail: "d", facts: "[]", terms: [], units: units),
            title: "T", parentIslandID: nil, anchor: nil
        )
        await subject.wait(for: job!.id)

        let document = coordinator.document[job!.islandID]?.island?.document
        #expect(document?.text == "root = Card([s])\ns = Steps([s1])\ns1 = StepsItem(\"mic\", \"x\")")
        #expect(document?.spoken == "Canvas hears you on device.")
        #expect(subject.jobs.first?.state == .complete(spoken: "Canvas hears you on device."))
        #expect(completed.first?.spoken == "Canvas hears you on device.",
                "the voice speaks the guarded sentence, not the model's")
        #expect(traces.collected.contains("authoring spoken replaced job=\(job!.id.uuidString) reason=number 50x"))
    }

    /// VOI-168: the spoken-line check (VOI-133) runs on a work job too,
    /// because a work job is now written from a report like any other. Until
    /// this the job's units were empty for `.work` and an invented number in
    /// the spoken line went out unchecked.
    @Test("a work job's spoken line is checked against the report it was written from")
    @MainActor
    func guardsTheSpokenLineOnWorkToo() async {
        let boardID = UUID()
        let (coordinator, _, _) = makeCoordinator(boardID: boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(coordinator, for: boardID)

        let outcome = AuthoringRunner.Outcome(
            text: "root = Card([h])\nh = CardHeader(\"A\", \"B\")",
            spoken: "it is 50x faster", stopReason: "end_turn"
        )
        let subject = AuthoringCoordinator(
            registry: registry, credential: { credential }, systemPrompt: "SYSTEM",
            model: { "claude-sonnet-5" }, enabled: { true },
            runner: fakeRunner(chunks: [], result: .success(outcome))
        )

        let units = [LookupUnit(kind: .claim, title: "What changed",
                                       body: "An upload retries three times.")]
        let debrief = LookupDebrief(
            background: "Uploads failed on the first error.",
            goal: "Retry three times.",
            changes: [.init(file: "Uploader.swift", why: "w", hunk: "@@ -1 +1 @@")]
        )
        let job = subject.author(
            boardID: boardID,
            source: .work(brief: "add a retry", debrief: debrief, units: units),
            title: "T", parentIslandID: nil, anchor: nil
        )
        await subject.wait(for: job!.id)

        #expect(coordinator.document[job!.islandID]?.island?.document?.spoken
                    == "An upload retries three times.")
    }

    /// House rule 6: an author that cannot draw a unit from what the report
    /// gave it asks the board's agent one question rather than guessing. The
    /// cap is one round — a second NEEDS on the second pass is ignored, or a
    /// model that always asks would never land an island.
    @Test("a NEEDS line asks the board's agent once and the island lands from the second pass")
    @MainActor
    func needsAsksTheSessionOnce() async {
        let boardID = UUID()
        let (coordinator, _, _) = makeCoordinator(boardID: boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(coordinator, for: boardID)

        let asked = AskLog()
        let calls = CallLog()
        let subject = AuthoringCoordinator(
            registry: registry, credential: { credential }, systemPrompt: "SYSTEM",
            model: { "claude-sonnet-5" }, enabled: { true },
            askSession: { board, question, _ in
                await MainActor.run { asked.append(board, question) }
                return "vad emits a silence flag every 20 ms."
            },
            runner: { request, _, _, _ in
                let pass = await MainActor.run { calls.append(request) }
                // The first pass asks; the second must not, and must still
                // land a document.
                return .success(AuthoringRunner.Outcome(
                    text: "root = Card([h\(pass)])\nh\(pass) = CardHeader(\"A\", \"B\")",
                    spoken: "x",
                    needs: pass == 1 ? "what does vad emit?" : "what else?",
                    stopReason: "end_turn"))
            }
        )

        let job = subject.author(boardID: boardID,
                                 source: .lookup(brief: "how does a turn work?", detail: "d",
                                                 facts: "[]", terms: []),
                                 title: "T", parentIslandID: nil, anchor: nil)
        await subject.wait(for: job!.id)

        #expect(asked.calls.count == 1, "one round, never two")
        #expect(asked.calls.first?.board == boardID)
        #expect(asked.calls.first?.question == "what does vad emit?")

        #expect(calls.requests.count == 2, "the same request goes out again with the answer in it")
        let second = AuthoringRunner.userPrompt(for: calls.requests[1])
        #expect(second.contains("Answer to what you needed:\nvad emits a silence flag every 20 ms."))
        #expect(second.contains("Question: how does a turn work?"), "the rest of the material is unchanged")

        let text = coordinator.document[job!.islandID]?.island?.document?.text ?? ""
        #expect(text.contains("h2"), "the second pass is what lands")
        #expect(!text.contains("NEEDS"))
    }

    // MARK: - VOI-134: who is asking, into the author's request

    /// R1 of the explanation ladder, at the last seam it crosses. The two
    /// lines the listener wrote about the person travel the brief, the run
    /// and the answer, and this is where they become something the author
    /// reads — `userPrompt`'s "The person asking:" line.
    @Test("a job authored with a reader carries it into the request, and into the prompt")
    @MainActor
    func authorCarriesTheReader() async {
        let boardID = UUID()
        let (coordinator, _, _) = makeCoordinator(boardID: boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(coordinator, for: boardID)
        let requests = RequestLog()

        let subject = AuthoringCoordinator(
            registry: registry, credential: { credential }, systemPrompt: "SYSTEM",
            model: { "claude-sonnet-5" }, enabled: { true },
            runner: { request, _, _, _ in
                requests.append(request)
                return .success(Self.outcome)
            }
        )
        let reader = "Asked about the gate twice today.\nA how-does question."
        let job = subject.author(
            boardID: boardID,
            source: .lookup(brief: "how does a turn work?", detail: "d", facts: "[]", terms: []),
            title: "T", parentIslandID: nil, anchor: nil, reader: reader
        )
        await subject.wait(for: job!.id)

        #expect(requests.collected.first?.reader == reader)
        #expect(AuthoringRunner.userPrompt(for: requests.collected[0])
                    .contains("The person asking: \(reader)"))
    }

    /// Bug 4: the form the person asked for and their own words cross the
    /// same seam the reader does, on the same call.
    @Test("a job authored with a form and the person's words carries both into the request")
    @MainActor
    func authorCarriesTheFormAndTheWords() async {
        let boardID = UUID()
        let (coordinator, _, _) = makeCoordinator(boardID: boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(coordinator, for: boardID)
        let requests = RequestLog()

        let subject = AuthoringCoordinator(
            registry: registry, credential: { credential }, systemPrompt: "SYSTEM",
            model: { "claude-sonnet-5" }, enabled: { true },
            runner: { request, _, _, _ in
                requests.append(request)
                return .success(Self.outcome)
            }
        )
        let job = subject.author(
            boardID: boardID,
            source: .lookup(brief: "how does a turn work?", detail: "d", facts: "[]", terms: []),
            title: "T", parentIslandID: nil, anchor: nil, reader: "an engineer",
            form: .walk, said: "Walk me through one."
        )
        await subject.wait(for: job!.id)

        #expect(requests.collected.first?.form == .walk)
        #expect(requests.collected.first?.said == "Walk me through one.")
        let prompt = AuthoringRunner.userPrompt(for: requests.collected[0])
        #expect(prompt.contains("They asked for: a walk through one real case"))
        #expect(prompt.contains("In their words: \"Walk me through one.\""))
    }

    /// The second pass rebuilds the same request with one section added. It
    /// must rebuild ALL of it: an author told who is asking on the first
    /// pass and nobody on the second would write the same island for two
    /// different people.
    @Test("the NEEDS second pass keeps the reader the first pass had")
    @MainActor
    func theNeedsSecondPassKeepsTheReader() async {
        let boardID = UUID()
        let (coordinator, _, _) = makeCoordinator(boardID: boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(coordinator, for: boardID)

        let calls = CallLog()
        let subject = AuthoringCoordinator(
            registry: registry, credential: { credential }, systemPrompt: "SYSTEM",
            model: { "claude-sonnet-5" }, enabled: { true },
            askSession: { _, _, _ in "vad emits a silence flag every 20 ms." },
            runner: { request, _, _, _ in
                let pass = await MainActor.run { calls.append(request) }
                return .success(AuthoringRunner.Outcome(
                    text: "root = Card([h\(pass)])\nh\(pass) = CardHeader(\"A\", \"B\")",
                    spoken: "x",
                    needs: pass == 1 ? "what does vad emit?" : nil,
                    stopReason: "end_turn"))
            }
        )
        let job = subject.author(
            boardID: boardID,
            source: .lookup(brief: "how does a turn work?", detail: "d", facts: "[]", terms: []),
            title: "T", parentIslandID: nil, anchor: nil,
            reader: "Knows the pipeline; a why question."
        )
        await subject.wait(for: job!.id)

        #expect(calls.requests.count == 2)
        #expect(calls.requests.map(\.reader)
                    == ["Knows the pipeline; a why question.", "Knows the pipeline; a why question."])
    }

    /// No seam wired, or an agent with nothing to add: the first pass's
    /// document is the island, and the call is never made twice.
    @Test("a NEEDS with no answer lands the first pass rather than waiting")
    @MainActor
    func needsWithNoAnswerLandsTheFirstPass() async {
        let boardID = UUID()
        let (coordinator, _, _) = makeCoordinator(boardID: boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(coordinator, for: boardID)

        let calls = CallLog()
        let subject = AuthoringCoordinator(
            registry: registry, credential: { credential }, systemPrompt: "SYSTEM",
            model: { "claude-sonnet-5" }, enabled: { true },
            runner: { request, _, _, _ in
                _ = await MainActor.run { calls.append(request) }
                return .success(AuthoringRunner.Outcome(
                    text: Self.outcome.text, spoken: "x",
                    needs: "what does vad emit?", stopReason: "end_turn"))
            }
        )
        let job = subject.author(boardID: boardID,
                                 source: .lookup(brief: "b", detail: "d", facts: "[]", terms: []),
                                 title: "T", parentIslandID: nil, anchor: nil)
        await subject.wait(for: job!.id)

        #expect(calls.requests.count == 1, "nothing to append means nothing to re-run")
        #expect(coordinator.document[job!.islandID]?.island?.document?.text == Self.outcome.text)
    }

    // MARK: - VOI-135: the author's own mistakes go back to the author

    @Test("a finished generation with an open callout and no root is invalid")
    @MainActor
    func incompleteDocumentIsDetected() {
        let errors = AuthoringCoordinator.structuralErrors(in: """
        header = CardHeader("What this document is", "Empty")
        note = Callout("Missing source"
        """)
        #expect(errors.contains("missing complete root = Card([...])"))
        #expect(errors.contains("line 2: incomplete or unbalanced statement"))
        #expect(AuthoringCoordinator.structuralErrors(in:
            "root = Card([header])\nheader = CardHeader(\"A\", \"B\")").isEmpty)
    }

    @Test("a rootless first pass lands locally with a rebuilt root, without a retry")
    @MainActor
    func malformedDocumentIsRepaired() async {
        let boardID = UUID()
        let (coordinator, _, _) = makeCoordinator(boardID: boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(coordinator, for: boardID)
        let calls = CallLog()
        let subject = AuthoringCoordinator(
            registry: registry, credential: { credential }, systemPrompt: "SYSTEM",
            model: { "claude-sonnet-5" }, enabled: { true },
            runner: { request, _, _, _ in
                _ = await MainActor.run { calls.append(request) }
                let text = "header = CardHeader(\"A\", \"B\")\nnote = Callout(\"unfinished\""
                return .success(AuthoringRunner.Outcome(text: text, spoken: "x", stopReason: "end_turn"))
            }
        )
        let job = subject.author(boardID: boardID,
                                 source: .lookup(brief: "b", detail: "d", facts: "[]", terms: []),
                                 title: "T", parentIslandID: nil, anchor: nil)
        await subject.wait(for: job!.id)
        #expect(calls.requests.count == 1)
        #expect(coordinator.document[job!.islandID]?.island?.document?.text
                == "root = Card([header])\nheader = CardHeader(\"A\", \"B\")")
    }

    @Test("a failed repair does not publish malformed output as complete")
    @MainActor
    func malformedDocumentRepairFails() async {
        let boardID = UUID()
        let (coordinator, _, _) = makeCoordinator(boardID: boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(coordinator, for: boardID)
        let calls = CallLog()
        let subject = AuthoringCoordinator(
            registry: registry, credential: { credential }, systemPrompt: "SYSTEM",
            model: { "claude-sonnet-5" }, enabled: { true },
            runner: { request, _, _, _ in
                _ = await MainActor.run { calls.append(request) }
                return .success(AuthoringRunner.Outcome(
                    text: "note = Callout(\"unfinished\"", spoken: "x", stopReason: "end_turn"))
            }
        )
        let job = subject.author(boardID: boardID,
                                 source: .lookup(brief: "b", detail: "d", facts: "[]", terms: []),
                                 title: "T", parentIslandID: nil, anchor: nil)
        await subject.wait(for: job!.id)
        #expect(calls.requests.count == 2)
        guard case .failed = coordinator.document[job!.islandID]?.island?.document?.status else {
            Issue.record("the malformed document must fail")
            return
        }
        #expect(coordinator.document[job!.islandID]?.island?.document?.text
                .hasPrefix("root = Card([outcome])") == true)
    }

    /// A name in `root` that no statement defines draws nothing, and a
    /// statement `root` never reaches is dropped silently by the island. The
    /// person sees a hole and the author never hears about it — so the
    /// coordinator checks the document it is about to land and hands the two
    /// lists back, once.
    @Test("a document naming a block it never defines is written again, and the clean pass lands")
    @MainActor
    func errorsGoBackToTheAuthorOnce() async {
        let boardID = UUID()
        let (coordinator, _, _) = makeCoordinator(boardID: boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(coordinator, for: boardID)

        let calls = CallLog()
        let traces = TraceLog()
        let subject = AuthoringCoordinator(
            registry: registry, credential: { credential }, systemPrompt: "SYSTEM",
            model: { "claude-sonnet-5" }, enabled: { true },
            runner: { request, _, _, _ in
                let pass = await MainActor.run { calls.append(request) }
                let text = pass == 1
                    ? "root = Card([h, wire])\nh = CardHeader(\"A\", \"B\")\nstray = Prose(\"nobody names me\")"
                    : "root = Card([h])\nh = CardHeader(\"A\", \"B\")"
                return .success(AuthoringRunner.Outcome(text: text, spoken: "x", stopReason: "end_turn"))
            }
        )
        subject.trace = { traces.append($0) }

        let job = subject.author(boardID: boardID,
                                 source: .lookup(brief: "b", detail: "d", facts: "[]", terms: []),
                                 title: "T", parentIslandID: nil, anchor: nil)
        await subject.wait(for: job!.id)

        #expect(calls.requests.count == 2, "one retry, and only because the first pass had errors")
        let second = AuthoringRunner.userPrompt(for: calls.requests[1])
        #expect(second.contains("Errors in your last island, fix them and write it again:"))
        #expect(second.contains("- undefined: wire"))
        // VOI-241: the unshown statement is fixed in code before the call,
        // so only the undefined name goes back to the model.
        #expect(!second.contains("- never shown"))
        #expect(traces.collected.contains("authoring errors job=\(job!.id.uuidString) undefined=1 unshown=0"),
                "\(traces.collected)")

        let text = coordinator.document[job!.islandID]?.island?.document?.text ?? ""
        #expect(text == "root = Card([h])\nh = CardHeader(\"A\", \"B\")", "the clean pass is what lands")
    }

    /// VOI-136: a `Variants` names its states in its third argument and
    /// nowhere else — that is the rule the author is given, because a state
    /// in `root` as well would draw the same figure twice, once still. The
    /// check that runs over every landing document has to read that array as
    /// naming blocks, or every variants island comes back with its states
    /// listed as "never shown" and the author is sent to fix what is right.
    @Test("figures named only inside a Variants array count as shown")
    @MainActor
    func variantFiguresCountAsShown() {
        let document = """
        root = Card([header, corpora])
        header = CardHeader("Bytes and tokens", "Two counts")
        corpora = Variants("The same 38 bytes", ["English", "Hindi"], [english, hindi])
        english = Sequence(["Editor", "Store"], [m1])
        hindi = Sequence(["Editor", "Store"], [m2])
        m1 = SequenceMessage("Editor", "Store", "9 token ids", "")
        m2 = SequenceMessage("Editor", "Store", "31 token ids", "")
        """
        let found = AuthoringCoordinator.errors(in: document)
        #expect(found.undefined.isEmpty, "\(found.undefined)")
        #expect(found.unshown.isEmpty, "the states are shown BY the variants block")
    }

    /// VOI-135/VOI-137: the author's own worked example must pass the check
    /// that runs over every landing document.
    ///
    /// Pair 1b of `AuthoringRunner.houseRules` writes the loop's figure as
    /// `wire = Flow(boxes, hops, "One request, end to end")` — the arrays
    /// handed over as bare positional arguments, which is the shape the rules
    /// tell the model to use. `referencedIDs` counted identifiers only inside
    /// `[...]`, so `boxes` and `hops` came back as "never shown" and the
    /// errors-back-to-author retry fired on a document written exactly as
    /// instructed. The document below is that example, copied.
    @Test("the author's own worked loop example has no errors")
    @MainActor
    func houseRulesLoopExampleIsClean() {
        let document = """
        root = Card([header, play, playEvidence])
        header = CardHeader("Where the 340 ms goes", "Seven hops, and 301 ms of them are the database")
        play = Loop("One request, hop by hop", [wire], [fr1, fr2, fr3, fr4, fr5, fr6, fr7])
        wire = Flow(boxes, hops, "One request, end to end")
        boxes = [browser, dns, cdn, lb, gw, cache, db]
        hops = [w1, w2, w3, w4, w5, w6]
        browser = FlowNode("browser", "Browser", "4 ms")
        dns = FlowNode("dns", "DNS", "11 ms")
        cdn = FlowNode("cdn", "CDN", "3 ms")
        lb = FlowNode("lb", "Load balancer", "2 ms")
        gw = FlowNode("gw", "Gateway", "18 ms")
        cache = FlowNode("cache", "Cache", "1 ms")
        db = FlowNode("db", "Database", "301 ms")
        w1 = FlowEdge("browser", "dns", "the host name")
        w2 = FlowEdge("dns", "cdn", "the resolved address")
        w3 = FlowEdge("cdn", "lb", "the miss")
        w4 = FlowEdge("lb", "gw", "the request")
        w5 = FlowEdge("gw", "cache", "the lookup key")
        w6 = FlowEdge("cache", "db", "the miss again")
        fr1 = Frame("The browser spends 4 ms building the request.", ["browser"], [], "t = 4 ms")
        fr2 = Frame("DNS answers in 11 ms.", ["dns"], ["browser>dns"], "t = 15 ms")
        fr3 = Frame("The CDN misses in 3 ms.", ["cdn"], ["dns>cdn"], "t = 18 ms")
        fr4 = Frame("The load balancer passes it on in 2 ms.", ["lb"], ["cdn>lb"], "t = 20 ms")
        fr5 = Frame("The gateway spends 18 ms.", ["gw"], ["lb>gw"], "t = 38 ms")
        fr6 = Frame("The cache misses in 1 ms.", ["cache"], ["gw>cache"], "t = 39 ms")
        fr7 = Frame("The database takes 301 ms. That is where the time is.", ["db"], ["cache>db"], "t = 340 ms")
        playEvidence = Evidence(["traces/page-load.json", "leaves out: the TLS handshake, which the trace did not time"])
        """
        let found = AuthoringCoordinator.errors(in: document)
        #expect(found.undefined.isEmpty, "\(found.undefined)")
        #expect(found.unshown.isEmpty, "\(found.unshown)")
    }

    /// And the fault the same array can hide: a state named in the switch
    /// that no statement defines draws a blank panel the person can click on
    /// to. It is invisible on the card, so it goes back to the author.
    @Test("a state named in a Variants array and never defined is caught")
    @MainActor
    func undefinedVariantFigureIsCaught() {
        let document = """
        root = Card([header, corpora])
        header = CardHeader("Bytes and tokens", "Two counts")
        corpora = Variants("The same 38 bytes", ["English", "Hindi"], [english, hindi])
        english = Sequence(["Editor", "Store"], [m1])
        m1 = SequenceMessage("Editor", "Store", "9 token ids", "")
        """
        let found = AuthoringCoordinator.errors(in: document)
        #expect(found.undefined == ["hindi"], "\(found.undefined)")
        #expect(found.unshown.isEmpty, "\(found.unshown)")
    }

    /// One retry, never two. If the repair still has unresolved references,
    /// the first structurally sound document is the safer version to keep.
    @Test("a second pass with the same errors keeps the first document")
    @MainActor
    func errorsThatRemainAreLanded() async {
        let boardID = UUID()
        let (coordinator, _, _) = makeCoordinator(boardID: boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(coordinator, for: boardID)

        let calls = CallLog()
        let traces = TraceLog()
        let subject = AuthoringCoordinator(
            registry: registry, credential: { credential }, systemPrompt: "SYSTEM",
            model: { "claude-sonnet-5" }, enabled: { true },
            runner: { request, _, _, _ in
                let pass = await MainActor.run { calls.append(request) }
                return .success(AuthoringRunner.Outcome(
                    text: "root = Card([h, wire\(pass)])\nh = CardHeader(\"A\", \"B\")",
                    spoken: "x", stopReason: "end_turn"))
            }
        )
        subject.trace = { traces.append($0) }

        let job = subject.author(boardID: boardID,
                                 source: .lookup(brief: "b", detail: "d", facts: "[]", terms: []),
                                 title: "T", parentIslandID: nil, anchor: nil)
        await subject.wait(for: job!.id)

        #expect(calls.requests.count == 2, "two calls, never three")
        #expect(traces.collected.contains("authoring errors remain job=\(job!.id.uuidString)"),
                "\(traces.collected)")
        let text = coordinator.document[job!.islandID]?.island?.document?.text ?? ""
        #expect(text.contains("wire1"), "the first pass is what lands")
    }

    @Test("a malformed repair keeps the first renderable document and uses the preferred route")
    @MainActor
    func malformedRepairKeepsFirst() async {
        let boardID = UUID()
        let (coordinator, _, _) = makeCoordinator(boardID: boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(coordinator, for: boardID)
        let calls = CallLog()
        let first = "root = Card([h, ghost])\nh = CardHeader(\"A\", \"B\")\nstray = Prose(\"unused\")"
        let subject = AuthoringCoordinator(
            registry: registry, credential: { credential }, systemPrompt: "SYSTEM",
            model: { "saral-fast" }, enabled: { true },
            resolveRepair: { _ in
                .route(ModelFallbackRoute(
                    route: "claudeAccount",
                    credential: VoiceCredential(kind: .claudeOAuth, token: "test"),
                    model: ModelCatalog.ID.claudeSonnet5, authorize: nil))
            },
            runner: { request, _, _, _ in
                let pass = await MainActor.run { calls.append(request) }
                return .success(AuthoringRunner.Outcome(
                    text: pass == 1 ? first : "root = Card([unit1, unit2,",
                    spoken: "answer", stopReason: "stop"))
            }
        )
        let job = subject.author(boardID: boardID,
                                 source: .lookup(brief: "b", detail: "d", facts: "[]", terms: []),
                                 title: "T", parentIslandID: nil, anchor: nil)
        await subject.wait(for: job!.id)
        #expect(calls.requests.map(\.model) == ["saral-fast", ModelCatalog.ID.claudeSonnet5])
        // The first document lands, with the statement it forgot to name
        // shown rather than dropped (F3a).
        #expect(coordinator.document[job!.islandID]?.island?.document?.text
                == first.replacingOccurrences(of: "Card([h, ghost])", with: "Card([h, ghost, stray])"))
    }


    // MARK: - Bug 2: the island's own render errors go back to the author

    /// `errors(in:)` reads the document text; a figure error only exists
    /// after the island has laid the figure out, so the page is the only
    /// thing that can report it. One retry, quoting the page's own lines.
    @Test("figure render errors from the island trigger one retry that quotes them, and a second report does nothing")
    @MainActor
    func renderErrorsRetryOnce() async {
        let boardID = UUID()
        let (coordinator, _, _) = makeCoordinator(boardID: boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(coordinator, for: boardID)

        let calls = CallLog()
        let traces = TraceLog()
        let subject = AuthoringCoordinator(
            registry: registry, credential: { credential }, systemPrompt: "SYSTEM",
            model: { "claude-sonnet-5" }, enabled: { true },
            runner: { request, _, _, onChunk in
                let pass = await MainActor.run { calls.append(request) }
                let text = pass == 1
                    ? "root = Card([h])\nh = CardHeader(\"A\", \"B\")"
                    : "root = Card([h2])\nh2 = CardHeader(\"Fixed\", \"B\")"
                // The retry streams too; nothing it emits may reach the card.
                onChunk(String(text.prefix(12)))
                await Task.yield()
                await Task.yield()
                onChunk(String(text.dropFirst(12)))
                await Task.yield()
                return .success(AuthoringRunner.Outcome(text: text, spoken: "x", stopReason: "end_turn"))
            }
        )
        subject.trace = { traces.append($0) }
        var completed: [AuthoringCoordinator.Job] = []
        let outcomes = IslandOutcomeSpy(observing: subject)
        defer { withExtendedLifetime(outcomes) {} }
        outcomes.onComplete = { job, _ in completed.append(job) }

        let job = subject.author(boardID: boardID,
                                 source: .lookup(brief: "b", detail: "d", facts: "[]", terms: []),
                                 title: "T", parentIslandID: nil, anchor: nil)
        await subject.wait(for: job!.id)
        #expect(calls.requests.count == 1, "a clean document is written once")

        let errors = [
            "fig: text deltas — no node named llm and chunker",
            "play: frame 1 — nothing in the figure is named llm",
        ]
        #expect(await subject.fixingRenderErrors(islandID: job!.islandID, errors: errors) == true)
        #expect(await subject.fixingRenderErrors(islandID: job!.islandID, errors: errors) == false,
                "one retry per job, never two")

        #expect(calls.requests.count == 2)
        #expect(calls.requests[1].errors?.contains("no node named llm and chunker") == true)
        #expect(calls.requests[1].errors?.contains("nothing in the figure is named llm") == true)
        #expect(traces.collected.contains("authoring render errors job=\(job!.id.uuidString) count=2"),
                "\(traces.collected)")

        let text = coordinator.document[job!.islandID]?.island?.document?.text ?? ""
        #expect(text == "root = Card([h2])\nh2 = CardHeader(\"Fixed\", \"B\")",
                "the retry's whole document is what lands, never a partial buffer")
        #expect(completed.count == 1,
                "the answer was announced when it first landed; a correction is not a second answer")
    }

    /// A retry that fails mid-stream must leave the island exactly as it
    /// was. Nothing it emitted was ever shown, so there is nothing to undo.
    @Test("a retry that fails after streaming leaves the first pass's island whole")
    @MainActor
    func aFailedRetryLeavesTheIslandWhole() async {
        let boardID = UUID()
        let (coordinator, _, _) = makeCoordinator(boardID: boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(coordinator, for: boardID)

        let first = "root = Card([h])\nh = CardHeader(\"A\", \"B\")"
        let calls = CallLog()
        let traces = TraceLog()
        let subject = AuthoringCoordinator(
            registry: registry, credential: { credential }, systemPrompt: "SYSTEM",
            model: { "claude-sonnet-5" }, enabled: { true },
            runner: { request, _, _, onChunk in
                let pass = await MainActor.run { calls.append(request) }
                if pass == 1 {
                    return .success(AuthoringRunner.Outcome(text: first, spoken: "x",
                                                            stopReason: "end_turn"))
                }
                onChunk("root = Card([broke")
                await Task.yield()
                await Task.yield()
                return .failure(.cancelled)
            }
        )
        subject.trace = { traces.append($0) }
        var completed = 0
        let outcomes = IslandOutcomeSpy(observing: subject)
        defer { withExtendedLifetime(outcomes) {} }
        outcomes.onComplete = { _, _ in completed += 1 }
        var failed = 0
        outcomes.onFailed = { _, _ in failed += 1 }

        let job = subject.author(boardID: boardID,
                                 source: .lookup(brief: "b", detail: "d", facts: "[]", terms: []),
                                 title: "T", parentIslandID: nil, anchor: nil)
        await subject.wait(for: job!.id)

        #expect(await subject.fixingRenderErrors(
            islandID: job!.islandID, errors: ["fig: a — no node named b"]) == true)

        #expect(coordinator.document[job!.islandID]?.island?.document?.text == first,
                "the half-written retry was never shown and never landed")
        #expect(coordinator.document[job!.islandID]?.island?.document?.status == .complete)
        #expect(subject.jobs.first?.state == .complete(spoken: "x"))
        #expect(completed == 1)
        #expect(failed == 0, "a failed correction does not fail a job that already landed")
        #expect(traces.collected.contains(
            "authoring render errors job=\(job!.id.uuidString) second pass failed — keeping the first"),
                "\(traces.collected)")
    }

    /// The retry re-runs the LAST pass, not the first. A job that asked the
    /// board's agent a `NEEDS:` question would otherwise be re-authored
    /// from a request that never carried the answer.
    @Test("a render retry after a NEEDS round keeps the agent's answer")
    @MainActor
    func renderRetryKeepsTheNeedsAnswer() async throws {
        let boardID = UUID()
        let (coordinator, _, _) = makeCoordinator(boardID: boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(coordinator, for: boardID)

        let calls = CallLog()
        let subject = AuthoringCoordinator(
            registry: registry, credential: { credential }, systemPrompt: "SYSTEM",
            model: { "claude-sonnet-5" }, enabled: { true },
            askSession: { _, _, _ in "vad emits a silence flag every 20 ms." },
            runner: { request, _, _, _ in
                let pass = await MainActor.run { calls.append(request) }
                return .success(AuthoringRunner.Outcome(
                    text: "root = Card([h])\nh = CardHeader(\"A\", \"B\")",
                    spoken: "x", needs: pass == 1 ? "what does vad emit?" : nil,
                    stopReason: "end_turn"))
            }
        )
        let job = subject.author(boardID: boardID,
                                 source: .lookup(brief: "b", detail: "d", facts: "[]", terms: []),
                                 title: "T", parentIslandID: nil, anchor: nil)
        await subject.wait(for: job!.id)
        #expect(calls.requests.count == 2, "the NEEDS round is the second call")

        #expect(await subject.fixingRenderErrors(
            islandID: job!.islandID, errors: ["fig: a — no node named b"]) == true)

        // Stop here, not crash on the index, when the retry never ran.
        try #require(calls.requests.count == 3)
        #expect(calls.requests[2].needsAnswer == "vad emits a silence flag every 20 ms.",
                "the retry re-runs the pass that wrote the island, answer and all")
        #expect(calls.requests[2].errors?.contains("no node named b") == true)
        _ = coordinator
    }

    /// An arity or type mistake is already caught on the document text
    /// before it is landed. Handing it back a second time from the page
    /// would spend a whole model call on a correction already made.
    @Test("render errors that are not about a figure do not trigger a retry")
    @MainActor
    func nonFigureErrorsDoNotRetry() async {
        let boardID = UUID()
        let (coordinator, _, _) = makeCoordinator(boardID: boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(coordinator, for: boardID)

        let calls = CallLog()
        let subject = AuthoringCoordinator(
            registry: registry, credential: { credential }, systemPrompt: "SYSTEM",
            model: { "claude-sonnet-5" }, enabled: { true },
            runner: { request, _, _, _ in
                _ = await MainActor.run { calls.append(request) }
                return .success(Self.outcome)
            }
        )
        let job = subject.author(boardID: boardID,
                                 source: .lookup(brief: "b", detail: "d", facts: "[]", terms: []),
                                 title: "T", parentIslandID: nil, anchor: nil)
        await subject.wait(for: job!.id)

        let errors = ["CardHeader takes 2 arg(s), got 3 (1 excess dropped)"]
        #expect(await subject.fixingRenderErrors(islandID: job!.islandID, errors: errors) == false)
        #expect(calls.requests.count == 1)
    }

    /// The island bundle reports a flattened field as a render error; it is
    /// a figure error like the rest, and it is worth one retry.
    @Test("a flattened field is a figure error, and an amendment never retries")
    @MainActor
    func flattenedFieldRetriesAndAmendmentsDoNot() async {
        #expect(AuthoringCoordinator.isFigureError(
            "fig: nodes was nested one level and has been flattened"))
        #expect(AuthoringCoordinator.isFigureError("fig: the figure has no edge from a to b"))
        #expect(AuthoringCoordinator.isFigureError("fig: label expects string but got component"))
        #expect(!AuthoringCoordinator.isFigureError("Prose takes 1 arg(s), got 2"))

        let boardID = UUID()
        let (coordinator, _, _) = makeCoordinator(boardID: boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(coordinator, for: boardID)
        _ = coordinator.mintIsland(
            id: "answer-1", type: "openui", title: "Answer",
            document: IslandDocument(source: .authored(jobID: UUID(), model: "m")), parentIslandID: nil
        )

        let calls = CallLog()
        let subject = AuthoringCoordinator(
            registry: registry, credential: { credential }, systemPrompt: "SYSTEM",
            model: { "claude-sonnet-5" }, enabled: { true },
            runner: { request, _, _, _ in
                _ = await MainActor.run { calls.append(request) }
                return .success(Self.outcome)
            }
        )
        let job = subject.author(
            boardID: boardID,
            source: .amend(existingDocument: "root = Card([h])", question: "q", anchorBlockID: nil,
                           material: .lookup(detail: "d", facts: "[]", terms: [])),
            title: "T", parentIslandID: nil, anchor: nil, into: "answer-1"
        )
        await subject.wait(for: job!.id)

        #expect(await subject.fixingRenderErrors(
            islandID: job!.islandID,
            errors: ["fig: nodes was nested one level and has been flattened"]) == false,
                "an amendment is never re-authored from a render error")
        #expect(calls.requests.count == 1)
    }

    /// The append-only `jobs` list holds one entry per pass, so an island
    /// that was authored and then amended has two. Looking the island up
    /// with `first` found the ORIGINAL job, whose landed pass is still on
    /// hand, and the retry wrote the first document back over the
    /// amendment — the reader watched their answer disappear. The latest
    /// job is the one that wrote what is on screen, and an amend job has no
    /// landed pass, so the amendment declines the retry it should decline.
    @Test("a render retry on an island that has since been amended leaves the amendment alone")
    @MainActor
    func renderRetryOnAnAmendedIslandDeclines() async {
        let boardID = UUID()
        let (coordinator, _, _) = makeCoordinator(boardID: boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(coordinator, for: boardID)
        _ = coordinator.mintIsland(
            id: "answer-1", type: "openui", title: "Cold start",
            document: IslandDocument(source: .authored(jobID: UUID(), model: "m")),
            parentIslandID: nil
        )

        let amended = """
        root = Card([h, s1, s2, ans, whys])
        h = CardHeader("Cold start", "Why the suite is slow")
        s1 = SectionItem("s1", "What happens", [b1])
        b1 = Prose("The model loads on first use.")
        s2 = SectionItem("s2", "The parser suite", [b2])
        b2 = Prose("It compiles every file.")
        \(Self.answerStatements)
        whys = Buttons([whyParser])
        whyParser = Button("Why the parser?", Action([@ToAssistant("Why the parser?")]), "secondary", "normal", "small")
        """
        let calls = CallLog()
        let subject = AuthoringCoordinator(
            registry: registry, credential: { credential }, systemPrompt: "SYSTEM",
            model: { "claude-sonnet-5" }, enabled: { true },
            runner: { request, _, _, _ in
                let pass = await MainActor.run { calls.append(request) }
                // A third call could only be the retry, and it is given a
                // document of its own so landing it would be visible.
                let text = pass == 1 ? Self.previousDocument
                    : (pass == 2 ? amended
                       : "root = Card([h])\nh = CardHeader(\"Relanded\", \"The first pass, again\")")
                return .success(AuthoringRunner.Outcome(
                    text: text,
                    spoken: pass == 1 ? "The explanation is on the canvas." : Self.amendSpoken,
                    stopReason: "end_turn"))
            }
        )

        let authored = subject.author(
            boardID: boardID, source: .lookup(brief: "b", detail: "d", facts: "[]", terms: []),
            title: "T", parentIslandID: nil, anchor: nil, into: "answer-1")
        await subject.wait(for: authored!.id)
        let amend = Self.amendJob(subject, boardID: boardID)
        await subject.wait(for: amend!.id)
        #expect(coordinator.document["answer-1"]?.island?.document?.text.contains(
            #"ansBody = Prose("The suite recompiles all 159 test files.")"#) == true,
                "the amendment is what is on screen before the retry is offered")

        #expect(await subject.fixingRenderErrors(
            islandID: "answer-1",
            errors: ["fig: nodes was nested one level and has been flattened"]) == false,
                "the latest job on this island is an amendment, and an amendment never retries")
        #expect(calls.requests.count == 2, "no third call: nothing was re-authored")
        let text = coordinator.document["answer-1"]?.island?.document?.text ?? ""
        #expect(text.contains(#"ansBody = Prose("The suite recompiles all 159 test files.")"#),
                "the amendment is still on the island, not the document it replaced")
    }

    /// The common path, and the one that must cost nothing: a document whose
    /// names all resolve is landed from the first call.
    @Test("a document with no errors is written once")
    @MainActor
    func aCleanDocumentIsWrittenOnce() async {
        let boardID = UUID()
        let (coordinator, _, _) = makeCoordinator(boardID: boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(coordinator, for: boardID)

        let calls = CallLog()
        let subject = AuthoringCoordinator(
            registry: registry, credential: { credential }, systemPrompt: "SYSTEM",
            model: { "claude-sonnet-5" }, enabled: { true },
            runner: { request, _, _, _ in
                _ = await MainActor.run { calls.append(request) }
                return .success(Self.outcome)
            }
        )
        let job = subject.author(boardID: boardID,
                                 source: .lookup(brief: "b", detail: "d", facts: "[]", terms: []),
                                 title: "T", parentIslandID: nil, anchor: nil)
        await subject.wait(for: job!.id)

        #expect(calls.requests.count == 1)
        #expect(coordinator.document[job!.islandID]?.island?.document?.text == Self.outcome.text)
    }

    /// Both reruns can happen to one job — the author asked a question and
    /// then wrote a broken island — and two is the cap on the pair. A third
    /// call is a job that never lands.
    @Test("a NEEDS line and an error rerun at most twice between them")
    @MainActor
    func needsAndErrorsShareOneCapOfTwo() async {
        let boardID = UUID()
        let (coordinator, _, _) = makeCoordinator(boardID: boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(coordinator, for: boardID)

        let calls = CallLog()
        let subject = AuthoringCoordinator(
            registry: registry, credential: { credential }, systemPrompt: "SYSTEM",
            model: { "claude-sonnet-5" }, enabled: { true },
            askSession: { _, _, _ in "vad emits a silence flag every 20 ms." },
            runner: { request, _, _, _ in
                let pass = await MainActor.run { calls.append(request) }
                return .success(AuthoringRunner.Outcome(
                    text: "root = Card([h, wire\(pass)])\nh = CardHeader(\"A\", \"B\")",
                    spoken: "x",
                    needs: pass == 1 ? "what does vad emit?" : nil,
                    stopReason: "end_turn"))
            }
        )
        let job = subject.author(boardID: boardID,
                                 source: .lookup(brief: "b", detail: "d", facts: "[]", terms: []),
                                 title: "T", parentIslandID: nil, anchor: nil)
        await subject.wait(for: job!.id)

        #expect(calls.requests.count == 3, "one NEEDS round, one errors round, and then it lands")
        let text = coordinator.document[job!.islandID]?.island?.document?.text ?? ""
        #expect(text.contains("wire2"), "the repair still had errors, so the prior draft remains")
    }

    /// Four pushes a second means most pushes land mid-line. The fold still
    /// has to render, so it carries a provisional root until the model's own
    /// root line has arrived whole.
    @Test("a push before the model's root line arrives still parses, showing the fold alone")
    @MainActor
    func pushBeforeTheRootLine() async {
        let boardID = UUID()
        let (coordinator, _, sent) = makeCoordinator(boardID: boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(coordinator, for: boardID)
        _ = coordinator.mintIsland(
            id: "working-1", type: "openui", title: "Working",
            document: IslandDocument(source: .activity(runID: UUID())), parentIslandID: nil
        )
        // Bring the page into existence so its `setDocument` messages are the
        // observable record of what each push actually rendered. Becoming
        // ready is itself one such message, carrying whatever the island held
        // at the time — so the count is taken here and only what comes after
        // it is this job's.
        coordinator.host(for: "working-1").handle(inbound: .unknown(type: "ready", raw: Data()))
        let baseline = sent.collected.count

        let subject = AuthoringCoordinator(
            registry: registry, credential: { credential }, systemPrompt: "SYSTEM",
            model: { "claude-sonnet-5" }, enabled: { true },
            runner: { _, _, _, onChunk in
                onChunk("root = Ca")
                await Task.yield(); await Task.yield()
                return .success(Self.outcome)
            }
        )
        subject.trace = { _ in }

        let job = subject.author(
            boardID: boardID, source: .lookup(brief: "b", detail: "d", facts: "[]", terms: []),
            title: "b", parentIslandID: nil, anchor: nil, into: "working-1", fold: Self.fold
        )
        await subject.wait(for: job!.id)

        let pushed = sent.collected.dropFirst(baseline).compactMap { row -> String? in
            guard row.id == "working-1", case let .setDocument(text, _) = row.message else { return nil }
            return text
        }
        guard let midStream = pushed.first else { Issue.record("no mid-stream push"); return }
        #expect(midStream.split(separator: "\n").first == "root = Card([w_fold])")
        #expect(!midStream.contains("root = Ca\n"), "half a statement must never reach the page")
        #expect(midStream.contains("w_fold = Accordion([w_worked])"))
    }

    /// A failed author must not leave the work invisible: the timeline the
    /// person watched is still there, with the reason under it.
    @Test("a failure into a targeted island leaves the failure callout under the folded timeline")
    @MainActor
    func failureLandsUnderTheFold() async {
        let boardID = UUID()
        let (coordinator, _, _) = makeCoordinator(boardID: boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(coordinator, for: boardID)
        _ = coordinator.mintIsland(
            id: "working-1", type: "openui", title: "Working",
            document: IslandDocument(source: .activity(runID: UUID())), parentIslandID: nil
        )

        let subject = AuthoringCoordinator(
            registry: registry, credential: { credential }, systemPrompt: "SYSTEM",
            model: { "claude-sonnet-5" }, enabled: { true },
            runner: fakeRunner(chunks: [], result: .failure(.http(status: 429, body: "slow down")))
        )
        subject.trace = { _ in }

        let job = subject.author(
            boardID: boardID, source: .lookup(brief: "b", detail: "d", facts: "[]", terms: []),
            title: "b", parentIslandID: nil, anchor: nil, into: "working-1", fold: Self.fold
        )
        await subject.wait(for: job!.id)

        let document = coordinator.document["working-1"]?.island?.document
        let text = document?.text ?? ""
        #expect(text.split(separator: "\n").first == "root = Card([outcome, w_fold])")
        #expect(text.contains(#"outcome = Callout("error", "Status", "http 429: slow down")"#))
        #expect(text.contains("w_worked = AccordionItem("), "the work the person watched is still on the card")
        if case let .failed(reason)? = document?.status {
            #expect(reason.contains("429"))
        } else {
            Issue.record("expected .failed, got \(String(describing: document?.status))")
        }
    }

    /// The one shape that must not lose an answer: the island the caller
    /// named is gone (a person removed it, a board was rebuilt). Minting is
    /// worse than nothing only if nothing were the alternative — it is not.
    @Test("targeting an island that is not on the board mints one rather than dropping the answer")
    @MainActor
    func targetingAMissingIslandFallsBackToMinting() async {
        let boardID = UUID()
        let (coordinator, _, _) = makeCoordinator(boardID: boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(coordinator, for: boardID)

        let subject = AuthoringCoordinator(
            registry: registry, credential: { credential }, systemPrompt: "SYSTEM",
            model: { "claude-sonnet-5" }, enabled: { true },
            runner: fakeRunner(chunks: [], result: .success(Self.outcome))
        )
        subject.trace = { _ in }

        let job = subject.author(
            boardID: boardID, source: .lookup(brief: "b", detail: "d", facts: "[]", terms: []),
            title: "b", parentIslandID: nil, anchor: nil, into: "gone", fold: Self.fold
        )
        #expect(job != nil)
        #expect(job?.islandID == AuthoringCoordinator.islandID(for: job!.id))
        await subject.wait(for: job!.id)
        #expect(coordinator.document[job!.islandID]?.island?.document?.text.contains("w_fold") == true)
    }

    @Test("a board that is not open has nothing to author onto")
    @MainActor
    func closedBoardMintsNothing() {
        let registry = CanvasCoordinatorRegistry()
        let subject = AuthoringCoordinator(
            registry: registry,
            credential: { credential },
            systemPrompt: "SYSTEM",
            model: { "claude-sonnet-5" },
            enabled: { true },
            runner: fakeRunner(chunks: [], result: .success(Self.outcome))
        )

        #expect(subject.author(boardID: UUID(), source: .lookup(brief: "b", detail: "d", facts: "[]", terms: []),
                               title: "Nowhere", parentIslandID: nil, anchor: nil) == nil)
        #expect(subject.jobs.isEmpty)
    }

    // MARK: - Landing an amendment (VOI-54, VOI-79)

    /// The document an amendment is asked about: a landed answer, spoken
    /// footer and all, with a whys row last before the footer — the shape
    /// house rule 10 describes to the model.
    private static let previousDocument = """
    root = Card([h, s1, s2, whys])
    h = CardHeader("Cold start", "Why the suite is slow")
    s1 = SectionItem("s1", "What happens", [b1])
    b1 = Prose("The model loads on first use.")
    s2 = SectionItem("s2", "The parser suite", [b2])
    b2 = Prose("It compiles every file.")
    whys = Buttons([whyParser])
    whyParser = Button("Why the parser?", Action([@ToAssistant("Why the parser?")]), "secondary", "normal", "small")
    """

    /// The two statements an obedient model adds, and nothing else.
    private static let answerStatements = """
    ans = SectionItem("ans", "Why ninety seconds", [ansBody])
    ansBody = Prose("The suite recompiles all 159 test files.")
    """

    private static let amendSpoken = "Two new blocks explain the ninety seconds."

    @MainActor
    private static func amendJob(
        _ subject: AuthoringCoordinator, boardID: UUID, anchorBlockID: String? = "s2", into islandID: String = "answer-1",
        material: AuthoringRunner.Request.Material = .lookup(detail: "the suite recompiles", facts: "[]", terms: [])
    ) -> AuthoringCoordinator.Job? {
        subject.author(
            boardID: boardID,
            source: .amend(existingDocument: previousDocument, question: "why ninety seconds?",
                           anchorBlockID: anchorBlockID, material: material),
            title: "why ninety seconds?", parentIslandID: nil, anchor: nil, into: islandID
        )
    }

    /// Every identifier the document defines, in order — the reading
    /// `WorkingDocumentBuilderTests`' "defined exactly once, root first"
    /// assertion makes, applied here to what an amendment lands.
    private static func statementIDs(of text: String) -> [String] {
        text.split(separator: "\n").compactMap {
            $0.split(separator: "=", maxSplits: 1).first?.trimmingCharacters(in: .whitespaces)
        }
    }

    @MainActor
    private static func board(with document: String) -> (UUID, BoardCanvasCoordinator, EventLog, CanvasCoordinatorRegistry) {
        let boardID = UUID()
        let (coordinator, events, _) = makeCoordinator(boardID: boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(coordinator, for: boardID)
        _ = coordinator.mintIsland(
            id: "answer-1", type: "openui", title: "Cold start",
            document: IslandDocument(text: document, status: .complete,
                                     source: .authored(jobID: UUID(), model: "m")),
            parentIslandID: nil
        )
        return (boardID, coordinator, events, registry)
    }

    /// The whole of the task in one test: the model obeyed rule 10, so its
    /// text lands as written — every old identifier still defined, the answer
    /// named right after the anchored block — in one journaled write that
    /// bumps the revision once and records the amendment on the document.
    @Test("an amendment that keeps every id lands as written and is recorded on the document")
    @MainActor
    func amendmentLandsInPlace() async {
        let (boardID, coordinator, events, registry) = Self.board(with: Self.previousDocument)
        let clock = ManualClock()
        let model = """
        root = Card([h, s1, s2, ans, whys])
        h = CardHeader("Cold start", "Why the suite is slow")
        s1 = SectionItem("s1", "What happens", [b1])
        b1 = Prose("The model loads on first use.")
        s2 = SectionItem("s2", "The parser suite", [b2])
        b2 = Prose("It compiles every file.")
        \(Self.answerStatements)
        whys = Buttons([whyParser])
        whyParser = Button("Why the parser?", Action([@ToAssistant("Why the parser?")]), "secondary", "normal", "small")
        """
        let traces = TraceLog()
        let subject = AuthoringCoordinator(
            registry: registry, credential: { credential }, systemPrompt: "SYSTEM",
            model: { "claude-sonnet-5" }, enabled: { true },
            runner: fakeRunner(chunks: [], result: .success(AuthoringRunner.Outcome(
                text: model, spoken: Self.amendSpoken, stopReason: "end_turn"))),
            clock: { clock.now }
        )
        subject.trace = { traces.append($0) }

        let before = events.collected.count
        let job = Self.amendJob(subject, boardID: boardID)
        #expect(job?.islandID == "answer-1", "an amendment writes into the document it amends")
        #expect(coordinator.conversationIslands().count == 1, "no second island")
        await subject.wait(for: job!.id)

        #expect(events.collected.count == before + 1, "one journaled write lands an amendment")
        let document = coordinator.document["answer-1"]?.island?.document
        let text = document?.text ?? ""
        #expect(text.components(separatedBy: "\n").first
                == "root = Card([h, s1, s2, ans, whys])")
        #expect(text.contains(#"ansBody = Prose("The suite recompiles all 159 test files.")"#))
        #expect(!text.contains("spokenAloudFooter"),
                "VOI-132: the spoken sentence is not written on the card")

        let ids = Self.statementIDs(of: text)
        #expect(ids.first == "root")
        #expect(Set(ids).count == ids.count, "every identifier is defined exactly once: \(ids)")

        #expect(document?.revision == 1)
        #expect(document?.status == .complete)
        #expect(document?.spoken == Self.amendSpoken)
        #expect(document?.amendments.count == 1)
        #expect(document?.amendments.first?.anchorBlockID == "s2")
        #expect(document?.amendments.first?.question == "why ninety seconds?")
        #expect(document?.amendments.first?.jobID == job!.id.uuidString)
        #expect(document?.amendments.first?.revision == 1, "the revision the amendment produced")
        #expect(document?.amendments.first?.at == clock.now)
        #expect(document?.amendments.first?.closedByAgent == false)
        // Nothing was dropped and nothing was out of place, so neither repair
        // trace is emitted.
        #expect(!traces.collected.contains { $0.hasPrefix("authoring amend repaired") })
        #expect(!traces.collected.contains { $0.hasPrefix("authoring amend moved") })
    }

    /// VOI-227: an amendment says which blocks it changed, as patches by the
    /// agent against the revision it read, and Canvas points at the first of
    /// them once the document is on the page. Nothing here waits for
    /// speech: the show follows the landing itself.
    @Test("an amendment that lands returns its changed blocks and shows the first one")
    @MainActor
    func amendmentShowsTheFirstChangedBlock() async throws {
        let boardID = UUID()
        let (coordinator, _, sent) = makeCoordinator(boardID: boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(coordinator, for: boardID)
        _ = coordinator.mintIsland(
            id: "answer-1", type: "openui", title: "Cold start",
            document: IslandDocument(text: Self.previousDocument, status: .complete,
                                     source: .authored(jobID: UUID(), model: "m")),
            parentIslandID: nil
        )
        coordinator.host(for: "answer-1").handle(inbound: .unknown(type: "ready", raw: Data()))
        let model = """
        root = Card([h, s1, s2, ans, whys])
        h = CardHeader("Cold start", "Why the suite is slow")
        s1 = SectionItem("s1", "What happens", [b1])
        b1 = Prose("The model loads on first use.")
        s2 = SectionItem("s2", "The parser suite", [b2])
        b2 = Prose("It compiles every file.")
        \(Self.answerStatements)
        whys = Buttons([whyParser])
        whyParser = Button("Why the parser?", Action([@ToAssistant("Why the parser?")]), "secondary", "normal", "small")
        """
        let subject = AuthoringCoordinator(
            registry: registry, credential: { credential }, systemPrompt: "SYSTEM",
            model: { "claude-sonnet-5" }, enabled: { true },
            runner: fakeRunner(chunks: [], result: .success(AuthoringRunner.Outcome(
                text: model, spoken: Self.amendSpoken, stopReason: "end_turn")))
        )

        let job = try #require(Self.amendJob(subject, boardID: boardID))
        await subject.wait(for: job.id)

        let landed = try #require(subject.jobs.first { $0.id == job.id })
        #expect(landed.patches.map(\.address) == [
            Address(surface: "answer-1", part: "ans"), Address(surface: "answer-1", part: "ansBody"),
        ])
        #expect(landed.patches.allSatisfy { $0.by == .agent("claude-sonnet-5") && $0.base == 0 })

        let messages = sent.collected.filter { $0.id == "answer-1" }.map(\.message)
        let lastDocument = messages.lastIndex { if case .setDocument = $0 { true } else { false } }
        let show = messages.lastIndex(of: .show(blockID: "ans", emphasis: .highlight))
        #expect(show != nil, "the first changed block is shown")
        if let lastDocument, let show { #expect(lastDocument < show) }
        #expect(coordinator.canvas.keepsLive("answer-1"), "the amended island is kept live for the show")
        // VOI-229 S2: the changed blocks lead the voice model's cue table.
        #expect(coordinator.contextMirror.cueTable(anchor: nil)?.rows.prefix(3).map(\.key)
                == ["root", "ans", "ansBody"])
    }

    /// Review of VOI-227: the first patch is the answer, not a block the
    /// answer happened to touch on the way in — a section whose child list
    /// gained it, a header the model reworded, a body line written first.
    @Test("an amendment's first patch is its answer, nested or not")
    func amendmentPatchesLeadWithTheAnswer() {
        let previous = """
        root = Card([h, s2])
        h = CardHeader("Cold start", "Why")
        s2 = SectionItem("s2", "The parser suite", [b2])
        b2 = Prose("It compiles every file.")
        """
        let nested = """
        root = Card([h, s2])
        h = CardHeader("Cold start", "Why")
        s2 = SectionItem("s2", "The parser suite", [b2, ans])
        b2 = Prose("It compiles every file.")
        ansBody = Prose("All 159 files.")
        ans = SectionItem("ans", "Why ninety seconds", [ansBody])
        """
        let reworded = """
        root = Card([h, s2, ans])
        h = CardHeader("Cold start", "Why the suite is slow")
        s2 = SectionItem("s2", "The parser suite", [b2])
        b2 = Prose("It compiles every file.")
        ansBody = Prose("All 159 files.")
        ans = SectionItem("ans", "Why ninety seconds", [ansBody])
        """
        for landed in [nested, reworded] {
            let patches = AuthoringCoordinator.patches(previous: previous, landed: landed,
                                                       islandID: "answer-1", base: 3, model: "m")
            #expect(patches.first?.address == Address(surface: "answer-1", part: "ans"))
        }
    }

    /// VOI-79: the agent's half of "either side can end this". The look-up
    /// behind this amendment said `complete: true` — it believes the
    /// questions it was given are fully answered — and that closes the
    /// thread it is landing into: `closedByAgent` on the amendment, and a
    /// trace naming the island.
    @Test("an amendment whose debrief says complete closes the thread it lands in")
    @MainActor
    func amendmentWithCompleteDebriefClosesTheThread() async {
        let (boardID, coordinator, _, registry) = Self.board(with: Self.previousDocument)
        let model = """
        root = Card([h, s1, s2, ans, whys])
        h = CardHeader("Cold start", "Why the suite is slow")
        s1 = SectionItem("s1", "What happens", [b1])
        b1 = Prose("The model loads on first use.")
        s2 = SectionItem("s2", "The parser suite", [b2])
        b2 = Prose("It compiles every file.")
        \(Self.answerStatements)
        whys = Buttons([whyParser])
        whyParser = Button("Why the parser?", Action([@ToAssistant("Why the parser?")]), "secondary", "normal", "small")
        """
        let debrief = LookupDebrief(
            background: "The helper was inline.", goal: "Give it a home.",
            changes: [.init(file: "f.swift", why: "w", hunk: "@@ -1 +1 @@")],
            complete: true
        )
        let traces = TraceLog()
        let subject = AuthoringCoordinator(
            registry: registry, credential: { credential }, systemPrompt: "SYSTEM",
            model: { "claude-sonnet-5" }, enabled: { true },
            runner: fakeRunner(chunks: [], result: .success(AuthoringRunner.Outcome(
                text: model, spoken: Self.amendSpoken, stopReason: "end_turn")))
        )
        subject.trace = { traces.append($0) }

        let job = Self.amendJob(subject, boardID: boardID, material: .work(debrief: debrief))
        await subject.wait(for: job!.id)

        let document = coordinator.document["answer-1"]?.island?.document
        #expect(document?.amendments.first?.closedByAgent == true)
        #expect(traces.collected.contains("authoring amend closed subject=answer-1"))
    }

    /// The other side of the same landing: material with no debrief at all
    /// — an amendment answered from a plain look-up — never closes, and the
    /// trace stays silent about it. This is the shape `amendmentLandsInPlace`
    /// already pins via `closedByAgent == false`; this test only pins that
    /// the trace line is absent, which that test does not check.
    @Test("an amendment answered from a plain look-up never closes, and the trace says nothing about it")
    @MainActor
    func amendmentFromLookupMaterialNeverCloses() async {
        let (boardID, coordinator, _, registry) = Self.board(with: Self.previousDocument)
        let model = """
        root = Card([h, s1, s2, ans, whys])
        h = CardHeader("Cold start", "Why the suite is slow")
        s1 = SectionItem("s1", "What happens", [b1])
        b1 = Prose("The model loads on first use.")
        s2 = SectionItem("s2", "The parser suite", [b2])
        b2 = Prose("It compiles every file.")
        \(Self.answerStatements)
        whys = Buttons([whyParser])
        whyParser = Button("Why the parser?", Action([@ToAssistant("Why the parser?")]), "secondary", "normal", "small")
        """
        let traces = TraceLog()
        let subject = AuthoringCoordinator(
            registry: registry, credential: { credential }, systemPrompt: "SYSTEM",
            model: { "claude-sonnet-5" }, enabled: { true },
            runner: fakeRunner(chunks: [], result: .success(AuthoringRunner.Outcome(
                text: model, spoken: Self.amendSpoken, stopReason: "end_turn")))
        )
        subject.trace = { traces.append($0) }

        let job = Self.amendJob(subject, boardID: boardID)
        await subject.wait(for: job!.id)

        let document = coordinator.document["answer-1"]?.island?.document
        #expect(document?.amendments.first?.closedByAgent == false)
        #expect(!traces.collected.contains { $0.hasPrefix("authoring amend closed") })
    }

    /// The model dropped four of the five statements it was told to keep.
    /// The previous text is taken instead, the statements it actually added
    /// are appended to it, and the answer is named after the anchor.
    @Test("an amendment that drops a block is repaired from the previous text")
    @MainActor
    func amendmentThatDropsBlocksIsRepaired() async {
        let (boardID, coordinator, events, registry) = Self.board(with: Self.previousDocument)
        let traces = TraceLog()
        let subject = AuthoringCoordinator(
            registry: registry, credential: { credential }, systemPrompt: "SYSTEM",
            model: { "claude-sonnet-5" }, enabled: { true },
            runner: fakeRunner(chunks: [], result: .success(AuthoringRunner.Outcome(
                text: "root = Card([ans])\n\(Self.answerStatements)",
                spoken: Self.amendSpoken, stopReason: "end_turn")))
        )
        subject.trace = { traces.append($0) }

        let before = events.collected.count
        let job = Self.amendJob(subject, boardID: boardID)
        await subject.wait(for: job!.id)

        #expect(events.collected.count == before + 1)
        let document = coordinator.document["answer-1"]?.island?.document
        let text = document?.text ?? ""
        #expect(text.components(separatedBy: "\n").first
                == "root = Card([h, s1, s2, ans, whys])",
                "the answer is named after the anchored block, the rest of the row as it was")
        for line in Self.previousDocument.components(separatedBy: "\n").dropFirst() {
            #expect(text.contains(line), "the model dropped \(line); the repair puts it back")
        }
        #expect(text.contains(#"ansBody = Prose("The suite recompiles all 159 test files.")"#))

        let ids = Self.statementIDs(of: text)
        #expect(ids.first == "root")
        #expect(Set(ids).count == ids.count, "every identifier is defined exactly once: \(ids)")

        #expect(traces.collected.contains("authoring amend repaired dropped=h,s1,b1,s2,b2,whys,whyParser kept=2"),
                "the trace names what the model dropped and how much of its own work was kept: \(traces.collected)")
        #expect(document?.amendments.count == 1)
    }

    /// Every identifier survived, so there is nothing to repair — but the
    /// answer went to the end of the row instead of after the anchor, which
    /// is VOI-54's "the anchor survives a re-render".
    @Test("an amendment that keeps every id but misplaces the answer is moved after the anchor")
    @MainActor
    func misplacedAmendmentIsMoved() async {
        let (boardID, coordinator, _, registry) = Self.board(with: Self.previousDocument)
        let model = """
        root = Card([h, s1, s2, whys, ans])
        h = CardHeader("Cold start", "Why the suite is slow")
        s1 = SectionItem("s1", "What happens", [b1])
        b1 = Prose("The model loads on first use.")
        s2 = SectionItem("s2", "The parser suite", [b2])
        b2 = Prose("It compiles every file.")
        whys = Buttons([whyParser])
        whyParser = Button("Why the parser?", Action([@ToAssistant("Why the parser?")]), "secondary", "normal", "small")
        \(Self.answerStatements)
        """
        let traces = TraceLog()
        let subject = AuthoringCoordinator(
            registry: registry, credential: { credential }, systemPrompt: "SYSTEM",
            model: { "claude-sonnet-5" }, enabled: { true },
            runner: fakeRunner(chunks: [], result: .success(AuthoringRunner.Outcome(
                text: model, spoken: Self.amendSpoken, stopReason: "end_turn")))
        )
        subject.trace = { traces.append($0) }

        let job = Self.amendJob(subject, boardID: boardID)
        await subject.wait(for: job!.id)

        let text = coordinator.document["answer-1"]?.island?.document?.text ?? ""
        #expect(text.components(separatedBy: "\n").first
                == "root = Card([h, s1, s2, ans, whys])")
        #expect(traces.collected.contains("authoring amend moved id=ans after=s2"), "\(traces.collected)")
        #expect(!traces.collected.contains { $0.hasPrefix("authoring amend repaired") },
                "nothing was dropped, so nothing was repaired")
        let ids = Self.statementIDs(of: text)
        #expect(Set(ids).count == ids.count, "every identifier is defined exactly once: \(ids)")
    }

    /// A model that answered with the document it was given added nothing.
    /// There is no amendment to record and nothing to land — including the
    /// partial buffer its own stream left on the card.
    @Test("an amendment that adds no new statement lands nothing and records nothing")
    @MainActor
    func amendmentWithNothingNewLandsNothing() async {
        let (boardID, coordinator, events, registry) = Self.board(with: Self.previousDocument)
        let traces = TraceLog()
        let subject = AuthoringCoordinator(
            registry: registry, credential: { credential }, systemPrompt: "SYSTEM",
            model: { "claude-sonnet-5" }, enabled: { true },
            runner: fakeRunner(chunks: ["root = Card([h, s1"], result: .success(AuthoringRunner.Outcome(
                text: Self.previousDocument, spoken: Self.amendSpoken, stopReason: "end_turn")))
        )
        subject.trace = { traces.append($0) }

        let before = events.collected.count
        let job = Self.amendJob(subject, boardID: boardID)
        await subject.wait(for: job!.id)

        #expect(events.collected.count == before, "nothing was added, so nothing is journaled")
        let document = coordinator.document["answer-1"]?.island?.document
        #expect(document?.text == Self.previousDocument,
                "the document is left as it was, half-streamed buffer and all")
        #expect(document?.revision == 0)
        #expect(document?.amendments.isEmpty == true)
        #expect(traces.collected.contains("authoring amend repaired dropped=none kept=0"), "\(traces.collected)")
        #expect(subject.jobs.first?.state == .complete(spoken: Self.amendSpoken))
    }

    /// With nothing anchored, the answer goes at the end of the row and no
    /// move is made — there is no anchor to be adjacent to.
    @Test("an amendment with no anchor is repaired to the end of the root's row")
    @MainActor
    func unanchoredAmendmentGoesLast() async {
        let (boardID, coordinator, _, registry) = Self.board(with: Self.previousDocument)
        let traces = TraceLog()
        let subject = AuthoringCoordinator(
            registry: registry, credential: { credential }, systemPrompt: "SYSTEM",
            model: { "claude-sonnet-5" }, enabled: { true },
            runner: fakeRunner(chunks: [], result: .success(AuthoringRunner.Outcome(
                text: "root = Card([ans])\n\(Self.answerStatements)",
                spoken: Self.amendSpoken, stopReason: "end_turn")))
        )
        subject.trace = { traces.append($0) }

        let job = Self.amendJob(subject, boardID: boardID, anchorBlockID: nil)
        await subject.wait(for: job!.id)

        let document = coordinator.document["answer-1"]?.island?.document
        #expect(document?.text.components(separatedBy: "\n").first
                == "root = Card([h, s1, s2, whys, ans])")
        #expect(document?.amendments.first?.anchorBlockID == nil)
        #expect(!traces.collected.contains { $0.hasPrefix("authoring amend moved") })
    }

    /// The previous document's statements, unchanged, for a model's answer to
    /// be built around — everything but the root line, which each test below
    /// writes for itself.
    private static let previousBody = """
    h = CardHeader("Cold start", "Why the suite is slow")
    s1 = SectionItem("s1", "What happens", [b1])
    b1 = Prose("The model loads on first use.")
    s2 = SectionItem("s2", "The parser suite", [b2])
    b2 = Prose("It compiles every file.")
    whys = Buttons([whyParser])
    whyParser = Button("Why the parser?", Action([@ToAssistant("Why the parser?")]), "secondary", "normal", "small")
    """

    /// A statement no other statement names renders nowhere (CONTRACT.md
    /// section 6). The model kept every identifier and wrote its answer, and
    /// then named it in nothing at all — so the answer goes into the root's
    /// row after the anchor, where an answer the reader can see belongs.
    @Test("an answer defined but named by nothing is put into the root's row after the anchor")
    @MainActor
    func orphanedAnswerIsPlaced() async {
        let (boardID, coordinator, _, registry) = Self.board(with: Self.previousDocument)
        let traces = TraceLog()
        let subject = AuthoringCoordinator(
            registry: registry, credential: { credential }, systemPrompt: "SYSTEM",
            model: { "claude-sonnet-5" }, enabled: { true },
            runner: fakeRunner(chunks: [], result: .success(AuthoringRunner.Outcome(
                text: """
                root = Card([h, s1, s2, whys])
                \(Self.previousBody)
                \(Self.answerStatements)
                """,
                spoken: Self.amendSpoken, stopReason: "end_turn")))
        )
        subject.trace = { traces.append($0) }

        let job = Self.amendJob(subject, boardID: boardID)
        await subject.wait(for: job!.id)

        let text = coordinator.document["answer-1"]?.island?.document?.text ?? ""
        #expect(text.components(separatedBy: "\n").first
                == "root = Card([h, s1, s2, ans, whys])")
        #expect(traces.collected.contains("authoring amend moved id=ans after=s2"), "\(traces.collected)")
    }

    /// The other half of the same question: an answer the model nested under
    /// the anchored section IS named by something, renders where it was put,
    /// and is left exactly there.
    @Test("an answer nested under the anchored block is left where the model put it")
    @MainActor
    func nestedAnswerIsLeftAlone() async {
        let (boardID, coordinator, _, registry) = Self.board(with: Self.previousDocument)
        let traces = TraceLog()
        let subject = AuthoringCoordinator(
            registry: registry, credential: { credential }, systemPrompt: "SYSTEM",
            model: { "claude-sonnet-5" }, enabled: { true },
            runner: fakeRunner(chunks: [], result: .success(AuthoringRunner.Outcome(
                text: """
                root = Card([h, s1, s2, whys])
                h = CardHeader("Cold start", "Why the suite is slow")
                s1 = SectionItem("s1", "What happens", [b1])
                b1 = Prose("The model loads on first use.")
                s2 = SectionItem("s2", "The parser suite", [b2, ans])
                b2 = Prose("It compiles every file.")
                ans = Prose("The suite recompiles all 159 test files.")
                whys = Buttons([whyParser])
                whyParser = Button("Why the parser?", Action([@ToAssistant("Why the parser?")]), "secondary", "normal", "small")
                """,
                spoken: Self.amendSpoken, stopReason: "end_turn")))
        )
        subject.trace = { traces.append($0) }

        let job = Self.amendJob(subject, boardID: boardID)
        await subject.wait(for: job!.id)

        let text = coordinator.document["answer-1"]?.island?.document?.text ?? ""
        #expect(text.components(separatedBy: "\n").first
                == "root = Card([h, s1, s2, whys])",
                "the answer is already under the anchored section; the row is not touched")
        #expect(text.contains(#"s2 = SectionItem("s2", "The parser suite", [b2, ans])"#))
        #expect(!traces.collected.contains { $0.hasPrefix("authoring amend moved") })
    }

    /// The answer is the block the model itself named in the root's row, not
    /// whichever new statement it happened to write first — a body line comes
    /// before the section that names it as often as not.
    @Test("the answer moved after the anchor is the block named in root, not the first line written")
    @MainActor
    func theAnswerIsTheBlockNamedInRoot() async {
        let (boardID, coordinator, _, registry) = Self.board(with: Self.previousDocument)
        let traces = TraceLog()
        let subject = AuthoringCoordinator(
            registry: registry, credential: { credential }, systemPrompt: "SYSTEM",
            model: { "claude-sonnet-5" }, enabled: { true },
            runner: fakeRunner(chunks: [], result: .success(AuthoringRunner.Outcome(
                text: """
                root = Card([h, s1, s2, whys, ans])
                h = CardHeader("Cold start", "Why the suite is slow")
                s1 = SectionItem("s1", "What happens", [b1])
                b1 = Prose("The model loads on first use.")
                s2 = SectionItem("s2", "The parser suite", [b2])
                b2 = Prose("It compiles every file.")
                ansBody = Prose("The suite recompiles all 159 test files.")
                ans = SectionItem("ans", "Why ninety seconds", [ansBody])
                whys = Buttons([whyParser])
                whyParser = Button("Why the parser?", Action([@ToAssistant("Why the parser?")]), "secondary", "normal", "small")
                """,
                spoken: Self.amendSpoken, stopReason: "end_turn")))
        )
        subject.trace = { traces.append($0) }

        let job = Self.amendJob(subject, boardID: boardID)
        await subject.wait(for: job!.id)

        let text = coordinator.document["answer-1"]?.island?.document?.text ?? ""
        #expect(text.components(separatedBy: "\n").first
                == "root = Card([h, s1, s2, ans, whys])",
                "`ansBody` was written first, but `ans` is the block the row names")
        #expect(traces.collected.contains("authoring amend moved id=ans after=s2"), "\(traces.collected)")
    }

    /// A model that keeps every identifier and then defines one of them a
    /// second time is not obedient either: two definitions of an identifier
    /// render as one and read as a document nobody checked. It takes the same
    /// repair as a dropped block.
    @Test("an amendment that redefines an existing block is repaired, not landed twice")
    @MainActor
    func redefinedBlockIsRepaired() async {
        let (boardID, coordinator, _, registry) = Self.board(with: Self.previousDocument)
        let traces = TraceLog()
        let subject = AuthoringCoordinator(
            registry: registry, credential: { credential }, systemPrompt: "SYSTEM",
            model: { "claude-sonnet-5" }, enabled: { true },
            runner: fakeRunner(chunks: [], result: .success(AuthoringRunner.Outcome(
                text: """
                root = Card([h, s1, s2, ans, whys])
                \(Self.previousBody)
                b2 = Prose("It compiles every file, twice.")
                \(Self.answerStatements)
                """,
                spoken: Self.amendSpoken, stopReason: "end_turn")))
        )
        subject.trace = { traces.append($0) }

        let job = Self.amendJob(subject, boardID: boardID)
        await subject.wait(for: job!.id)

        let text = coordinator.document["answer-1"]?.island?.document?.text ?? ""
        let ids = Self.statementIDs(of: text)
        #expect(ids.first == "root")
        #expect(Set(ids).count == ids.count, "every identifier is defined exactly once: \(ids)")
        #expect(text.contains(#"b2 = Prose("It compiles every file.")"#), "the document's own line stands")
        #expect(!text.contains("twice"), "the model's second definition is not landed")
        #expect(text.components(separatedBy: "\n").first
                == "root = Card([h, s1, s2, ans, whys])")
        #expect(traces.collected.contains("authoring amend repaired dropped=none kept=2"),
                "\(traces.collected)")
    }

    /// The other half of "kept every id and still malformed": a document
    /// whose first statement is not `root`. It is the shape every document
    /// this app renders is held to (`WorkingDocumentBuilder`'s own output is
    /// asserted to lead with `root`), and a model that keeps every identifier
    /// can still break it, so it takes the same repair.
    @Test("an amendment whose first statement is not root is repaired")
    @MainActor
    func rootNotFirstIsRepaired() async {
        let (boardID, coordinator, _, registry) = Self.board(with: Self.previousDocument)
        let traces = TraceLog()
        let subject = AuthoringCoordinator(
            registry: registry, credential: { credential }, systemPrompt: "SYSTEM",
            model: { "claude-sonnet-5" }, enabled: { true },
            runner: fakeRunner(chunks: [], result: .success(AuthoringRunner.Outcome(
                text: """
                h = CardHeader("Cold start", "Why the suite is slow")
                root = Card([h, s1, s2, ans, whys])
                s1 = SectionItem("s1", "What happens", [b1])
                b1 = Prose("The model loads on first use.")
                s2 = SectionItem("s2", "The parser suite", [b2])
                b2 = Prose("It compiles every file.")
                whys = Buttons([whyParser])
                whyParser = Button("Why the parser?", Action([@ToAssistant("Why the parser?")]), "secondary", "normal", "small")
                \(Self.answerStatements)
                """,
                spoken: Self.amendSpoken, stopReason: "end_turn")))
        )
        subject.trace = { traces.append($0) }

        let job = Self.amendJob(subject, boardID: boardID)
        await subject.wait(for: job!.id)

        let text = coordinator.document["answer-1"]?.island?.document?.text ?? ""
        let ids = Self.statementIDs(of: text)
        #expect(ids.first == "root", "the landed document leads with root: \(ids)")
        #expect(Set(ids).count == ids.count, "every identifier is defined exactly once: \(ids)")
        #expect(text.components(separatedBy: "\n").first
                == "root = Card([h, s1, s2, ans, whys])")
        #expect(traces.collected.contains { $0.hasPrefix("authoring amend repaired") },
                "\(traces.collected)")
    }

    /// A failed amendment must not journal the half-streamed buffer over the
    /// document the reader is looking at: the answer never arrived, and the
    /// document as it stood is still true.
    @Test("a failed amendment leaves the document it was amending exactly as it was")
    @MainActor
    func failedAmendmentKeepsTheDocument() async {
        let (boardID, coordinator, events, registry) = Self.board(with: Self.previousDocument)
        var failures: [(AuthoringCoordinator.Job, String)] = []
        let subject = AuthoringCoordinator(
            registry: registry, credential: { credential }, systemPrompt: "SYSTEM",
            model: { "claude-sonnet-5" }, enabled: { true },
            runner: fakeRunner(chunks: ["root = Card([h, s1"],
                               result: .failure(.http(status: 429, body: "slow down")))
        )
        subject.trace = { _ in }
        let outcomes = IslandOutcomeSpy(observing: subject)
        defer { withExtendedLifetime(outcomes) {} }
        outcomes.onFailed = { job, reason in failures.append((job, reason)) }

        let before = events.collected.count
        let job = Self.amendJob(subject, boardID: boardID)
        await subject.wait(for: job!.id)

        #expect(events.collected.count == before + 1, "one journaled write: the failure")
        let document = coordinator.document["answer-1"]?.island?.document
        #expect(document?.text == Self.previousDocument)
        #expect(document?.status == .failed(reason: "http 429: slow down"))
        #expect(document?.amendments.isEmpty == true)
        #expect(failures.count == 1)
    }

    // MARK: - VOI-54: the last reader's questions, anticipated

    /// What a brief is about, which is what earlier questions are looked up
    /// by. The pull request wins over the ticket where a brief names both,
    /// and a bare number is nobody's pull request.
    @Test("a brief's subject is the pull request it names, else the ticket, else nothing")
    func briefSubjects() {
        #expect(CurrentState.subject(in: "explain PR 22 for me") == "#22")
        #expect(CurrentState.subject(in: "walk me through #22") == "#22")
        #expect(CurrentState.subject(in: "https://github.com/x/y/pull/22") == "#22")
        #expect(CurrentState.subject(in: "explain VOI-54") == "VOI-54")
        #expect(CurrentState.subject(in: "PR 22, which is VOI-54") == "#22")
        #expect(CurrentState.subject(in: "why does startup take 22 seconds?") == nil)
        #expect(CurrentState.subject(in: "what did we decide about latency?") == nil)
    }

    /// The compounding half of the ticket, at the seam the app wires: the
    /// subject is parsed out of the brief, the questions asked about it
    /// anywhere in this repository ride into the request, and the trace says
    /// what was found.
    @Test("a look-up naming a pull request carries the earlier questions into the request")
    @MainActor
    func anticipatesForALookUp() async {
        let boardID = UUID()
        let (coordinator, _, _) = makeCoordinator(boardID: boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(coordinator, for: boardID)
        let requests = RequestLog()
        let traces = TraceLog()
        var asked: [(board: UUID, subject: String)] = []

        let subject = AuthoringCoordinator(
            registry: registry, credential: { credential }, systemPrompt: "SYSTEM",
            model: { "claude-sonnet-5" }, enabled: { true },
            anticipate: { board, subject in
                asked.append((board, subject))
                // Two of the three at the same block — what a repository with
                // a much-asked-about paragraph really hands back.
                return [PriorQuestion(blockID: "s2", question: "Why does it open the file twice?"),
                        PriorQuestion(blockID: "s2", question: "an older question at the same block"),
                        PriorQuestion(blockID: "s5", question: "What breaks without it?")]
            },
            runner: { request, _, _, _ in
                requests.append(request)
                return .success(Self.outcome)
            }
        )
        subject.trace = { traces.append($0) }

        let job = subject.author(
            boardID: boardID,
            source: .lookup(brief: "explain PR 22 for me", detail: "d", facts: "[]", terms: []),
            title: "t", parentIslandID: nil, anchor: nil
        )
        await subject.wait(for: job!.id)

        #expect(asked.map(\.subject) == ["#22"])
        #expect(asked.first?.board == boardID)

        let carried = requests.collected.first?.priorQuestions ?? []
        #expect(carried.map(\.blockID) == ["s2", "s5"])
        #expect(carried.first?.question == "Why does it open the file twice?")
        // Rule 11 names each answer `<blockID>Asked`. Two of them with one
        // identifier is a hard error in an openui-lang document — the same
        // invariant `WorkingDocumentBuilderTests` pins for a rendered one.
        let ids = carried.map { "\($0.blockID)Asked" }
        #expect(Set(ids).count == ids.count)
        #expect(ids == ["s2Asked", "s5Asked"])

        #expect(traces.collected.contains("authoring anticipated subject=#22 questions=2"),
                "the count is what reached the prompt, after one-per-block")
    }

    /// A click on a document the person is reading right now: they are
    /// holding their own question, and somebody else's pre-answered one
    /// belongs nowhere near it.
    @Test("a follow-up and a brief that names no change anticipate nothing")
    @MainActor
    func anticipatesNothingWithoutASubject() async {
        let boardID = UUID()
        let (coordinator, _, _) = makeCoordinator(boardID: boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(coordinator, for: boardID)
        let requests = RequestLog()
        let traces = TraceLog()
        var asked = 0

        let subject = AuthoringCoordinator(
            registry: registry, credential: { credential }, systemPrompt: "SYSTEM",
            model: { "claude-sonnet-5" }, enabled: { true },
            anticipate: { _, _ in
                asked += 1
                return [PriorQuestion(blockID: "s2", question: "should never be asked for")]
            },
            runner: { request, _, _, _ in
                requests.append(request)
                return .success(Self.outcome)
            }
        )
        subject.trace = { traces.append($0) }

        let followUp = subject.author(
            boardID: boardID,
            source: .followUp(question: "why:s2 on PR 22?", parentDocument: "root = Card([])",
                              anchorText: nil),
            title: "t", parentIslandID: nil, anchor: nil
        )
        await subject.wait(for: followUp!.id)

        let openQuestion = subject.author(
            boardID: boardID,
            source: .lookup(brief: "what did we decide about latency?", detail: "d", facts: "[]", terms: []),
            title: "t", parentIslandID: nil, anchor: nil
        )
        await subject.wait(for: openQuestion!.id)

        #expect(asked == 0)
        #expect(requests.collected.allSatisfy { $0.priorQuestions.isEmpty })
        #expect(!traces.collected.contains { $0.hasPrefix("authoring anticipated") })
    }

    /// An amendment writes over a document somebody is READING. Every other
    /// job streams its buffer onto a card that is either blank or showing its
    /// own work; this one would replace an answer with a half-written
    /// fragment and then put it back. So an amendment shows nothing until it
    /// has something to show: no mid-stream push, no trailing push scheduled,
    /// one landing.
    @Test("an amendment pushes nothing mid-stream and lands in one write")
    @MainActor
    func amendmentDoesNotPushMidStream() async {
        let boardID = UUID()
        let (coordinator, _, sent) = makeCoordinator(boardID: boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(coordinator, for: boardID)
        _ = coordinator.mintIsland(
            id: "answer-1", type: "openui", title: "Cold start",
            document: IslandDocument(text: Self.previousDocument, status: .complete,
                                     source: .authored(jobID: UUID(), model: "m")),
            parentIslandID: nil
        )

        let model = """
        root = Card([h, s1, s2, ans, whys])
        h = CardHeader("Cold start", "Why the suite is slow")
        s1 = SectionItem("s1", "What happens", [b1])
        b1 = Prose("The model loads on first use.")
        s2 = SectionItem("s2", "The parser suite", [b2])
        b2 = Prose("It compiles every file.")
        \(Self.answerStatements)
        whys = Buttons([whyParser])
        whyParser = Button("Why the parser?", Action([@ToAssistant("Why the parser?")]), "secondary", "normal", "small")
        """
        let scheduler = ManualScheduler()
        let clock = ManualClock()
        let subject = AuthoringCoordinator(
            registry: registry, credential: { credential }, systemPrompt: "SYSTEM",
            model: { "claude-sonnet-5" }, enabled: { true },
            runner: fakeRunner(
                chunks: model.components(separatedBy: "\n").map { $0 + "\n" },
                result: .success(AuthoringRunner.Outcome(
                    text: model, spoken: Self.amendSpoken, stopReason: "end_turn"))
            ),
            clock: { clock.now }, scheduler: scheduler.schedule
        )
        subject.trace = { _ in }

        coordinator.host(for: "answer-1").handle(inbound: .unknown(type: "ready", raw: Data()))
        let baseline = sent.documentPushes(for: "answer-1")

        let job = Self.amendJob(subject, boardID: boardID)
        await subject.wait(for: job!.id)

        #expect(scheduler.pending.isEmpty, "an amendment schedules no trailing push")
        #expect(sent.documentPushes(for: "answer-1") - baseline == 1,
                "one push, the landing; saw \(sent.documentPushes(for: "answer-1") - baseline)")
        let document = coordinator.document["answer-1"]?.island?.document
        #expect(document?.text.contains(#"ansBody = Prose("The suite recompiles all 159 test files.")"#) == true)
        #expect(document?.amendments.count == 1)
    }

    // MARK: - The painter's working-memory entry (VOI-175)

    @Test("an island that lands writes one painter entry, and removing the island takes it away")
    @MainActor
    func landedIslandIsInWorkingMemory() async {
        let boardID = UUID()
        let (coordinator, _, _) = makeCoordinator(boardID: boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(coordinator, for: boardID)
        let memory = PainterRecordingWriter()
        coordinator.workingMemory = memory

        let subject = AuthoringCoordinator(
            registry: registry,
            credential: { credential },
            systemPrompt: "SYSTEM",
            model: { "claude-sonnet-5" },
            enabled: { true },
            runner: fakeRunner(chunks: ["root = Card([h])"], result: .success(Self.outcome))
        )
        subject.workingMemory = memory

        let job = subject.author(
            boardID: boardID,
            source: .lookup(brief: "why does it start cold?", detail: "the model loads", facts: "[]", terms: []),
            title: "Why does it start cold?", parentIslandID: nil, anchor: nil
        )
        let islandID = "answer-\(job!.id.uuidString.lowercased())"
        await subject.wait(for: job!.id)

        #expect(memory.writes.count == 1)
        let write = try! #require(memory.writes.first)
        #expect(write.hasPrefix("upsert island-\(islandID) source=painter On the board: "))

        _ = coordinator.removeIsland(islandID: islandID)
        #expect(memory.writes.count == 2)
        #expect(memory.writes[1] == "remove island-\(islandID)")
    }

}

/// Records what the painter writes into a board's working memory (VOI-175).
private final class PainterRecordingWriter: WorkingMemoryCacheWriting, @unchecked Sendable {
    private let lock = NSLock()
    private var _writes: [String] = []
    var writes: [String] { lock.lock(); defer { lock.unlock() }; return _writes }

    func upsert(boardID: UUID, id: String, text: String, source: String) {
        lock.lock(); _writes.append("upsert \(id) source=\(source) \(text)"); lock.unlock()
    }
    func remove(boardID: UUID, id: String) {
        lock.lock(); _writes.append("remove \(id)"); lock.unlock()
    }
}

// MARK: - A video attached after authoring started (VOI-194)

/// Holds one async call open until the test lets it finish.
private actor Gate {
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var open = false

    func wait() async {
        guard !open else { return }
        await withCheckedContinuation { waiting.append($0) }
    }

    func release() {
        open = true
        waiting.forEach { $0.resume() }
        waiting.removeAll()
    }
}

/// Counts renderer calls and records the briefs they were given.
private final class RenderLog: @unchecked Sendable {
    private let lock = NSLock()
    private var _briefs: [VideoBrief] = []
    var briefs: [VideoBrief] { lock.lock(); defer { lock.unlock() }; return _briefs }
    func append(_ brief: VideoBrief) { lock.lock(); _briefs.append(brief); lock.unlock() }
}

@Suite("AuthoringCoordinator.attachVideo")
struct AuthoringCoordinatorAttachVideoTests {

    private static let outcome = AuthoringRunner.Outcome(
        text: "root = Card([h])\nh = CardHeader(\"Cold start\", \"Why it is slow\")",
        spoken: "The explanation is on the canvas.",
        stopReason: "end_turn"
    )

    private static let brief = VideoBrief(
        title: "The request journey", summary: "The queue holds the request.",
        narration: "The queue holds the request.", evidence: ["Sources/Queue.swift:40"],
        targetUnitTitles: ["The request journey"])

    @MainActor
    private static func subject(
        boardID: UUID, runnerGate: Gate?, renderGate: Gate, renders: RenderLog,
        renderer: Bool = true
    ) -> (AuthoringCoordinator, BoardCanvasCoordinator) {
        let (coordinator, _, _) = makeCoordinator(boardID: boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(coordinator, for: boardID)
        let outcome = Self.outcome
        let render: AuthoringCoordinator.VideoRenderer = { brief in
            renders.append(brief)
            await renderGate.wait()
            return .success(VideoAsset(source: "canvas-media://\(brief.jobID)/video.mp4",
                                       transcript: brief.narration))
        }
        let authoring = AuthoringCoordinator(
            registry: registry,
            credential: { credential },
            systemPrompt: "SYSTEM",
            model: { "claude-sonnet-5" },
            enabled: { true },
            videoRenderer: renderer ? render : nil,
            runner: { _, _, _, _ in
                await runnerGate?.wait()
                return .success(outcome)
            }
        )
        return (authoring, coordinator)
    }

    @Test("a video attached while the job streams lands in the island with the answer, rendered once")
    @MainActor
    func attachWhileStreaming() async {
        let boardID = UUID()
        let runnerGate = Gate(), renderGate = Gate(), renders = RenderLog()
        let (authoring, board) = Self.subject(boardID: boardID, runnerGate: runnerGate,
                                              renderGate: renderGate, renders: renders)
        let job = authoring.author(
            boardID: boardID, source: .lookup(brief: "why?", detail: "d", facts: "[]", terms: []),
            title: "Why?", parentIslandID: nil, anchor: nil
        )!

        #expect(authoring.attachVideo(jobID: job.id, brief: Self.brief))
        await runnerGate.release()
        await authoring.wait(for: job.id)

        let text = board.document[job.islandID]?.island?.document?.text ?? ""
        #expect(text.contains("intuitionVideo = Video(\"The request journey\""))
        #expect(text.contains("\"pending\""))
        #expect(text.contains("h = CardHeader(\"Cold start\""))

        await renderGate.release()
        await authoring.waitForVideo(jobID: job.id)
        #expect(renders.briefs.count == 1)
        #expect(renders.briefs.first?.jobID == job.id.uuidString.lowercased())
        #expect(board.document[job.islandID]?.island?.document?.text.contains("\"ready\"") == true)
    }

    @Test("a video attached after the job landed patches the island, and a second attach does nothing")
    @MainActor
    func attachAfterLanding() async {
        let boardID = UUID()
        let renderGate = Gate(), renders = RenderLog()
        let (authoring, board) = Self.subject(boardID: boardID, runnerGate: nil,
                                              renderGate: renderGate, renders: renders)
        let job = authoring.author(
            boardID: boardID, source: .lookup(brief: "why?", detail: "d", facts: "[]", terms: []),
            title: "Why?", parentIslandID: nil, anchor: nil
        )!
        await authoring.wait(for: job.id)
        #expect(board.document[job.islandID]?.island?.document?.text.contains("intuitionVideo") == false)

        #expect(authoring.attachVideo(jobID: job.id, brief: Self.brief))
        let text = board.document[job.islandID]?.island?.document?.text ?? ""
        #expect(text.contains("root = Card([h, intuitionVideo])"))
        #expect(text.contains("\"pending\""))

        #expect(!authoring.attachVideo(jobID: job.id, brief: Self.brief), "one video per job")

        await renderGate.release()
        await authoring.waitForVideo(jobID: job.id)
        #expect(renders.briefs.count == 1)
        #expect(board.document[job.islandID]?.island?.document?.text.contains("\"ready\"") == true)
    }

    @Test("attaching does nothing without a renderer or for a job this coordinator never started")
    @MainActor
    func attachNoOps() async {
        let boardID = UUID()
        let renderGate = Gate(), renders = RenderLog()
        let (authoring, board) = Self.subject(boardID: boardID, runnerGate: nil,
                                              renderGate: renderGate, renders: renders, renderer: false)
        let job = authoring.author(
            boardID: boardID, source: .lookup(brief: "why?", detail: "d", facts: "[]", terms: []),
            title: "Why?", parentIslandID: nil, anchor: nil
        )!
        await authoring.wait(for: job.id)
        #expect(!authoring.attachVideo(jobID: job.id, brief: Self.brief))
        #expect(board.document[job.islandID]?.island?.document?.text.contains("intuitionVideo") == false)

        let (withRenderer, _) = Self.subject(boardID: UUID(), runnerGate: nil,
                                             renderGate: renderGate, renders: renders)
        #expect(!withRenderer.attachVideo(jobID: UUID(), brief: Self.brief))
        #expect(renders.briefs.isEmpty)
    }
}

// MARK: - A new island for the person's turn is shown on first content

extension AuthoringCoordinatorTests {

    /// The view used to reach a new island only through the voice's pointer
    /// line, which is dropped when the person speaks first. A job that mints
    /// an island for the person's own question shows it once, the first time
    /// it has anything on it.
    private static func showLines(_ traces: TraceLog) -> [String] {
        traces.collected.filter { $0.hasPrefix("authoring show new island") }
    }

    @Test("a minted island for the person's question is shown once, on its first content")
    @MainActor
    func mintedIslandIsShownOnceOnFirstContent() async throws {
        let boardID = UUID()
        let (coordinator, _, _) = makeCoordinator(boardID: boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(coordinator, for: boardID)
        let traces = TraceLog()
        let subject = AuthoringCoordinator(
            registry: registry, credential: { credential }, systemPrompt: "SYSTEM",
            model: { "claude-sonnet-5" }, enabled: { true },
            runner: fakeRunner(chunks: ["root = ", "Card([h])\n", "h = CardHeader(\"Cold\")"],
                               result: .success(Self.outcome))
        )
        subject.trace = { traces.append($0) }

        let job = try #require(subject.author(
            boardID: boardID, source: .lookup(brief: "why cold?", detail: "d", facts: "[]", terms: []),
            title: "Why cold?", parentIslandID: nil, anchor: nil))
        await subject.wait(for: job.id)

        #expect(Self.showLines(traces) == ["authoring show new island id=\(job.islandID)"])
        #expect(coordinator.canvas.shownIslandID == job.islandID)
        #expect(coordinator.canvas.selectedIslandID == job.islandID, "the camera was free, so it moved")
    }

    @Test("an amendment in place is not shown as a new island")
    @MainActor
    func amendmentIsNotShownAsANewIsland() async throws {
        let (boardID, coordinator, _, registry) = Self.board(with: Self.previousDocument)
        let traces = TraceLog()
        let subject = AuthoringCoordinator(
            registry: registry, credential: { credential }, systemPrompt: "SYSTEM",
            model: { "claude-sonnet-5" }, enabled: { true },
            runner: fakeRunner(chunks: [], result: .success(AuthoringRunner.Outcome(
                text: Self.previousDocument, spoken: Self.amendSpoken, stopReason: "end_turn")))
        )
        subject.trace = { traces.append($0) }

        let job = try #require(Self.amendJob(subject, boardID: boardID))
        await subject.wait(for: job.id)
        #expect(Self.showLines(traces).isEmpty, "\(traces.collected)")
        #expect(coordinator.conversationIslands().count == 1, "it wrote into the island it amends")
    }

    @Test("a new island does not move a camera another island holds")
    @MainActor
    func newIslandLeavesAHeldCameraAlone() async throws {
        let (boardID, coordinator, _, registry) = Self.board(with: Self.previousDocument)
        coordinator.canvas.capture("answer-1")
        let traces = TraceLog()
        let subject = AuthoringCoordinator(
            registry: registry, credential: { credential }, systemPrompt: "SYSTEM",
            model: { "claude-sonnet-5" }, enabled: { true },
            runner: fakeRunner(chunks: ["root = Card([h])\n"], result: .success(Self.outcome))
        )
        subject.trace = { traces.append($0) }

        let job = try #require(subject.author(
            boardID: boardID, source: .lookup(brief: "why cold?", detail: "d", facts: "[]", terms: []),
            title: "Why cold?", parentIslandID: "answer-1", anchor: nil))
        await subject.wait(for: job.id)

        #expect(Self.showLines(traces).count == 1)
        #expect(coordinator.canvas.focusedIslandID == "answer-1")
        #expect(coordinator.canvas.selectedIslandID == "answer-1", "the held camera did not move")
    }

    // Post-wave-3 hand run: a voice turn's own new island takes the camera
    // from a clicked or presented island, so it is the island in view (and
    // the cue table) for "walk me through it". Everything else keeps the
    // hold rule.

    private static let sectioned = AuthoringRunner.Outcome(
        text: previousDocument, spoken: "The comparison is on the canvas.", stopReason: "end_turn")

    @MainActor
    private static func voiceTurnIsland(_ registry: CanvasCoordinatorRegistry,
                                        boardID: UUID) async throws -> AuthoringCoordinator.Job {
        let subject = AuthoringCoordinator(
            registry: registry, credential: { credential }, systemPrompt: "SYSTEM",
            model: { "claude-sonnet-5" }, enabled: { true },
            runner: fakeRunner(chunks: ["root = Card([h])\n"], result: .success(sectioned)))
        let job = try #require(subject.author(
            boardID: boardID,
            source: .voiceTurn(question: "compare X and Y", outline: "X and Y differ.",
                               context: VoiceTurnContext()),
            title: "compare X and Y", parentIslandID: nil, anchor: nil))
        await subject.wait(for: job.id)
        return job
    }

    @Test("a voice turn's new island takes the camera from a clicked island")
    @MainActor
    func voiceTurnIslandTakesCameraFromClick() async throws {
        let (boardID, coordinator, _, registry) = Self.board(with: Self.previousDocument)
        coordinator.canvas.viewportSize = BoardSize(width: 1000, height: 600)
        coordinator.canvas.capture("answer-1")
        let job = try await Self.voiceTurnIsland(registry, boardID: boardID)
        #expect(coordinator.canvas.focusedIslandID == nil, "the click on the old island is let go")
        #expect(coordinator.canvas.islandInViewID == job.islandID)
        #expect(coordinator.canvas.selectedIslandID == job.islandID, "the camera moved to it")
        #expect(coordinator.contextMirror.cueTable(anchor: nil)?.rows.first?.address.surface == job.islandID)
    }

    @Test("a voice turn's new island takes over full screen from a presented island")
    @MainActor
    func voiceTurnIslandTakesOverPresentation() async throws {
        let (boardID, coordinator, _, registry) = Self.board(with: Self.previousDocument)
        coordinator.canvas.viewportSize = BoardSize(width: 1000, height: 600)
        #expect(coordinator.presentIsland("answer-1"))
        let job = try await Self.voiceTurnIsland(registry, boardID: boardID)
        #expect(coordinator.canvas.presentedIslandID == job.islandID, "still full screen, now on the new island")
        #expect(coordinator.canvas.islandInViewID == job.islandID)
        #expect(coordinator.contextMirror.cueTable(anchor: nil)?.rows.first?.address.surface == job.islandID)
    }

    @Test("an amendment shown elsewhere still leaves a clicked island's camera alone")
    @MainActor
    func amendmentKeepsTheHoldRule() async throws {
        let (boardID, coordinator, _, registry) = Self.board(with: Self.previousDocument)
        _ = coordinator.mintIsland(
            id: "answer-2", type: "openui", title: "Other",
            document: IslandDocument(text: Self.previousDocument, status: .complete,
                                     source: .authored(jobID: UUID(), model: "m")),
            parentIslandID: nil)
        coordinator.canvas.viewportSize = BoardSize(width: 1000, height: 600)
        coordinator.canvas.capture("answer-1")
        let subject = AuthoringCoordinator(
            registry: registry, credential: { credential }, systemPrompt: "SYSTEM",
            model: { "claude-sonnet-5" }, enabled: { true },
            runner: fakeRunner(chunks: [], result: .success(AuthoringRunner.Outcome(
                text: Self.previousDocument, spoken: Self.amendSpoken, stopReason: "end_turn"))))
        let job = try #require(Self.amendJob(subject, boardID: boardID, into: "answer-2"))
        await subject.wait(for: job.id)
        #expect(coordinator.canvas.focusedIslandID == "answer-1")
        #expect(coordinator.canvas.islandInViewID == "answer-1", "the held camera did not move")
    }
}

// MARK: - An amendment with no changed blocks still brings its island into view

extension AuthoringCoordinatorTests {

    /// VOI-229 S5 review, item 5: a voice turn passes `onShown`, which took
    /// the place of the driver's `focusIsland`; the view then moves only to
    /// an amendment's first patch. An amendment that changed no block moved
    /// it nowhere.
    @Test("an amendment that lands with no changed blocks shows its island")
    @MainActor
    func amendmentWithNoPatchesShowsIsland() async throws {
        let boardID = UUID()
        let (coordinator, _, _) = makeCoordinator(boardID: boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(coordinator, for: boardID)
        _ = coordinator.mintIsland(
            id: "answer-1", type: "openui", title: "Cold start",
            document: IslandDocument(text: Self.previousDocument, status: .complete,
                                     source: .authored(jobID: UUID(), model: "m")),
            parentIslandID: nil
        )
        coordinator.host(for: "answer-1").handle(inbound: .unknown(type: "ready", raw: Data()))
        let subject = AuthoringCoordinator(
            registry: registry, credential: { credential }, systemPrompt: "SYSTEM",
            model: { "claude-sonnet-5" }, enabled: { true },
            runner: fakeRunner(chunks: [], result: .success(AuthoringRunner.Outcome(
                text: Self.previousDocument, spoken: Self.amendSpoken, stopReason: "end_turn")))
        )

        let job = try #require(Self.amendJob(subject, boardID: boardID))
        await subject.wait(for: job.id)

        let landed = try #require(subject.jobs.first { $0.id == job.id })
        #expect(landed.patches.isEmpty, "\(landed.patches.map(\.address))")
        #expect(coordinator.canvas.shownIslandID == "answer-1", "the amended island is brought into view")
    }
}
