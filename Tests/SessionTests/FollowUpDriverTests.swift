import Foundation
import Testing
@testable import Base
@testable import Runtime
@testable import Whiteboard
@testable import Compose
@testable import Stage
@testable import VoiceTurn

// VOI-28, the generative-UI ticket — T11. The two rules worth pinning about
// the thing that finally calls `author`: it fires exactly once per answered
// look-up, and a click on an authored island produces a second island whose
// parent edge points at the first.
//
// Same harness as `AuthoringCoordinatorTests` — a real coordinator over a
// collected event log, a real registry, and a fake runner in place of the
// provider call. No test here sleeps and none reaches the network.

@MainActor
private final class Log {
    private(set) var events: [JournalEvent] = []
    func append(_ event: JournalEvent) { events.append(event) }
}

private final class SilentClock: DeltaCoalescerClock, @unchecked Sendable {
    func now() async -> TimeInterval { 0 }
    func scheduleFlush(deadline: TimeInterval, action: @escaping @Sendable () async -> Void) async {}
}

@MainActor
private func makeBoard(_ boardID: UUID) -> (BoardCanvasCoordinator, Log) {
    let log = Log()
    let coordinator = BoardCanvasCoordinator(
        boardID: boardID,
        sessionID: "sess-followup",
        events: [],
        appendEvent: { log.append($0) },
        narrationSink: { _ in },
        sendToPage: { _, _ in },
        clock: SilentClock()
    )
    return (coordinator, log)
}

private let credential = VoiceCredential(kind: .chatGPTSubscription, token: "")

private let parentDocument = """
root = Card([header, sections, s2Why])
header = CardHeader("Cold start", "Why the first turn is slow")
sections = SectionBlock([s2])
s2 = SectionItem("s2", "Forking the parent", [s2body])
s2body = TextContent("Each look-up forks the parent session.")
s2WhyButton = Button("Why?", Action([@ToAssistant("why:s2")]), "secondary")
s2Why = Buttons([s2WhyButton])
"""

/// Stands in for the live conversation. `delivers` is the whole point: a
/// driver whose `sendTurn` says "no live conversation" must still answer the
/// click, and that fallback is what the second click test pins.
@MainActor
private final class TurnLog {
    private(set) var turns: [(question: String, context: String, islandID: String, blockID: String?)] = []
    var delivers = true
    func send(_ question: String, _ context: String, _ islandID: String, _ blockID: String?) -> Bool {
        turns.append((question, context, islandID, blockID))
        return delivers
    }
}

/// Records what the model was actually asked, so a test can assert the
/// follow-up carried the anchored block rather than only that a job started.
@MainActor
private final class RequestLog {
    private(set) var requests: [AuthoringRunner.Request] = []
    func append(_ request: AuthoringRunner.Request) { requests.append(request) }
}

@MainActor
private final class FocusLog {
    private(set) var ids: [(UUID, String)] = []
    func append(_ boardID: UUID, _ islandID: String) { ids.append((boardID, islandID)) }
}

/// The driver's own narration. Locked rather than main-actor-isolated
/// because `trace` is a `@Sendable` closure.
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

/// A landed answer already on the board — what an anchored question is asked
/// OF, and what an amendment has to come back still containing.
private let subjectDocument = """
root = Card([h, s1, s2])
h = CardHeader("Cold start", "Why the suite is slow")
s1 = SectionItem("s1", "What happens", [b1])
b1 = Prose("The model loads on first use.")
s2 = SectionItem("s2", "The parser suite", [b2])
b2 = Prose("It compiles every file.")
"""

/// What an obedient model returns for an amendment of `subjectDocument`:
/// every identifier kept, two new statements, the first of them named right
/// after the anchored block.
private let amendedSubjectDocument = """
root = Card([h, s1, s2, ans])
h = CardHeader("Cold start", "Why the suite is slow")
s1 = SectionItem("s1", "What happens", [b1])
b1 = Prose("The model loads on first use.")
s2 = SectionItem("s2", "The parser suite", [b2])
b2 = Prose("It compiles every file.")
ans = SectionItem("ans", "Why ninety seconds", [ansBody])
ansBody = Prose("The suite recompiles all 159 test files.")
"""

/// Puts a finished, authored document on the board — an island an anchored
/// question can name as its subject.
@MainActor
private func mintAuthoredIsland(
    _ board: BoardCanvasCoordinator, id: String, text: String = subjectDocument
) {
    _ = board.mintIsland(
        id: id, type: "openui", title: "Cold start",
        document: IslandDocument(
            text: text, status: .complete, source: .authored(jobID: UUID(), model: "m")
        ),
        parentIslandID: nil
    )
}

@MainActor
private func makeAuthoring(
    registry: CanvasCoordinatorRegistry, requests: RequestLog, text: String,
    traces: TraceLog? = nil
) -> AuthoringCoordinator {
    makeAuthoring(registry: registry, requests: requests, traces: traces) {
        .success(AuthoringRunner.Outcome(
            text: text, spoken: "It is on the canvas.", stopReason: "end_turn"
        ))
    }
}

/// Holds one model call open until the test lets it finish. Two amendments of
/// one document are only a race if the test can say which of them lands
/// first; without this, the order two fake runners finish in is whatever the
/// scheduler picks.
private actor Release {
    private var waiting: CheckedContinuation<Void, Never>?
    private var released = false

    func wait() async {
        guard !released else { return }
        await withCheckedContinuation { waiting = $0 }
    }

    func go() {
        released = true
        waiting?.resume()
        waiting = nil
    }
}

/// The same harness with the model's answer left to the caller, so a test can
/// ask what a FAILED amendment does to the board, hold one call open, and
/// capture the coordinator's own narration alongside the driver's.
@MainActor
private func makeAuthoring(
    registry: CanvasCoordinatorRegistry, requests: RequestLog, traces: TraceLog? = nil,
    result: @escaping @Sendable () async -> Result<AuthoringRunner.Outcome, AuthoringRunner.Failure>
) -> AuthoringCoordinator {
    let coordinator = AuthoringCoordinator(
        registry: registry,
        credential: { credential },
        systemPrompt: "SYSTEM",
        model: { "claude-sonnet-5" },
        enabled: { true },
        runner: { request, _, _, _ in
            await MainActor.run { requests.append(request) }
            return await result()
        }
    )
    coordinator.trace = { traces?.append($0) }
    return coordinator
}

private func lookupRun(boardID: UUID, brief: String,
                       reader: String? = nil) -> WorkRun {
    var run = WorkRun(
        id: UUID(), brief: brief, cwd: "/tmp", parentSessionID: "parent",
        verb: .claude, scope: .board(id: boardID, sessionID: "sess-followup"),
        startedAt: Date(timeIntervalSince1970: 1_800_000_000), state: .running, finishedAt: nil
    )
    run.reader = reader
    return run
}

@Suite("FollowUpDriver")
struct FollowUpDriverTests {

    /// The defect this task exists to prevent: an answered look-up whose
    /// terminal callback arrives twice must not put two identical
    /// explanations on the board.
    @Test("an answered look-up authors exactly once, however many times the answer is delivered")
    @MainActor
    func authorsOncePerLookup() async {
        let boardID = UUID()
        let (board, _) = makeBoard(boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(board, for: boardID)

        let requests = RequestLog()
        let authoring = makeAuthoring(registry: registry, requests: requests, text: parentDocument)
        let driver = FollowUpDriver(registry: registry, authoring: authoring, trace: { _ in })

        let run = lookupRun(boardID: boardID, brief: "why does it start cold?")
        let answer = LookupAnswer(spoken: "It loads the model.", detail: "The model is loaded from disk.")

        let first = driver.lookupAnswered(run, answer: answer)
        let second = driver.lookupAnswered(run, answer: answer)

        #expect(first != nil)
        #expect(second == nil, "the second delivery of the same run must author nothing")
        #expect(authoring.jobs.count == 1)
        await authoring.wait(for: first!.id)
        #expect(requests.requests.count == 1)

        // With no working-island driver wired, there is nothing to merge
        // into, so the answer still gets an island of its own — hung off the
        // working island the look-up owns.
        let islandID = AuthoringCoordinator.islandID(for: first!.id)
        #expect(board.document[islandID]?.island?.document?.parentIslandID
                    == WorkingIslandDriver.islandID(for: run))
    }

    /// VOI-134, R1: the two lines the listener wrote about the person came
    /// in on the tool call and rode the run. This is the seam where they
    /// reach the author, and it is the only one that knows both.
    @Test("an answered look-up hands the run's reader to the authoring request")
    @MainActor
    func carriesTheReaderToTheAuthor() async {
        let boardID = UUID()
        let (board, _) = makeBoard(boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(board, for: boardID)

        let requests = RequestLog()
        let authoring = makeAuthoring(registry: registry, requests: requests, text: parentDocument)
        let driver = FollowUpDriver(registry: registry, authoring: authoring, trace: { _ in })

        let reader = "Asked about cold start earlier; knows the model is on disk.\nA why question."
        let run = lookupRun(boardID: boardID, brief: "why does it start cold?", reader: reader)
        let job = driver.lookupAnswered(run, answer: LookupAnswer(
            spoken: "It loads the model.", detail: "d"
        ))
        await authoring.wait(for: job!.id)

        #expect(requests.requests.first?.reader == reader)
    }

    /// And a run nobody described leaves it to the author's own default.
    @Test("a look-up with no reader authors a request whose reader is nil")
    @MainActor
    func aRunWithNoReaderSaysNothing() async {
        let boardID = UUID()
        let (board, _) = makeBoard(boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(board, for: boardID)

        let requests = RequestLog()
        let authoring = makeAuthoring(registry: registry, requests: requests, text: parentDocument)
        let driver = FollowUpDriver(registry: registry, authoring: authoring, trace: { _ in })

        let run = lookupRun(boardID: boardID, brief: "why does it start cold?")
        let job = driver.lookupAnswered(run, answer: LookupAnswer(
            spoken: "It loads the model.", detail: "d"
        ))
        await authoring.wait(for: job!.id)

        #expect(requests.requests.first?.reader == nil)
    }

    // MARK: - One island per question (the owner's "merge them")

    /// The owner's ruling, 2026-09-07 evening: the answer is written INTO the
    /// working island, under a fold of the timeline. No second island, no
    /// second arrow — the arrow the working island already carries, labelled
    /// with the brief, is the conversation edge.
    @Test("an answered look-up authors into its own working island, folding the timeline above the answer")
    @MainActor
    func authorsIntoTheWorkingIsland() async {
        let boardID = UUID()
        let (board, _) = makeBoard(boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(board, for: boardID)

        let workingIslands = WorkingIslandDriver(registry: registry, authoringEnabled: { true })
        let requests = RequestLog()
        let authoring = makeAuthoring(
            registry: registry, requests: requests,
            text: "root = Card([header])\nheader = CardHeader(\"VOI-55 is a skeleton\", \"Two seams are stubs\")"
        )
        let driver = FollowUpDriver(
            registry: registry, authoring: authoring, workingIslands: workingIslands, trace: { _ in }
        )

        let run = lookupRun(boardID: boardID, brief: "why is VOI-55 stubbed?")
        workingIslands.runStarted(run)
        workingIslands.event(run, AgentStreamEvent(kind: .toolUse(id: "1", name: "Read", inputJSON: "{}")))
        workingIslands.runFinished(run, spoken: "Two seams are stubs.", failure: nil, authorFollows: true)

        let working = WorkingIslandDriver.islandID(for: run)
        let job = driver.lookupAnswered(run, answer: LookupAnswer(
            spoken: "Two seams are stubs.", detail: "d"
        ))
        #expect(job?.islandID == working, "the answer goes into the island that did the work")
        await authoring.wait(for: job!.id)

        #expect(board.conversationIslands().count == 1, "one island per question")
        #expect(board.conversationEdges().isEmpty, "no second arrow")

        let text = board.document[working]?.island?.document?.text ?? ""
        // VOI-132: the sentence the voice said is NOT on the card — the
        // island is read while it is spoken, so printing it says the answer
        // twice in one second.
        // a043afbe: the fold is one small line under the answer.
        #expect(text.split(separator: "\n").first == "root = Card([header, w_fold])")
        #expect(!text.contains("spokenAloudFooter"))
        // VOI-101: the fold is headed by what the exploration WAS — the calls,
        // the files and the clock. VOI-96: inside it the steps hang off a
        // `Timeline`, which is what carries the rail, the per-row state icon
        // and the relative timestamp when a reader opens the fold back up.
        #expect(text.contains(#"w_fold = WorkFold("Explored · 1 tool call · 0:00", [w_timeline])"#))
        #expect(text.contains("w_timeline = Timeline([w_c1])"))
        #expect(text.contains(
            // d4b35f54: the tool's name is not printed after the title.
            #"w_c1 = TimelineStep("w_c1", "Reading a file", "", "done", "now", "", "Reading a file", "{}", "")"#
        ))
        #expect(board.document[working]?.label == "VOI-55 is a skeleton",
                "the island is named by its answer once there is one")
    }

    // MARK: - Anchored means amend (VOI-54, VOI-79)

    /// One anchored look-up, started and finished on `workingIslands` — the
    /// state `lookupAnswered` is always called in. The subject is also the
    /// origin, because an anchored question is asked of an island the person
    /// is pointing at, and that is what draws the arrow at mint.
    @MainActor
    private static func anchoredRun(
        boardID: UUID, subject: String?, block: String?, on workingIslands: WorkingIslandDriver
    ) -> WorkRun {
        var run = lookupRun(boardID: boardID, brief: "why ninety seconds?")
        run.originIslandID = subject
        run.result.amends = subject.map { Address(surface: $0, part: block) }
        workingIslands.runStarted(run)
        workingIslands.event(run, AgentStreamEvent(kind: .toolUse(id: "1", name: "Read", inputJSON: "{}")))
        workingIslands.runFinished(run, spoken: "The suite recompiles.", failure: nil, authorFollows: true)
        return run
    }

    /// The rule, in one test: a question asked with something highlighted
    /// amends the document it was asked on, in place, after the block it was
    /// asked about. No sibling island is minted, and the working island that
    /// did the exploring folds away rather than being merged into the answer.
    @Test("an anchored answer amends the island it was asked on rather than minting a sibling")
    @MainActor
    func anchoredAnswerAmendsItsSubject() async {
        let boardID = UUID()
        let (board, _) = makeBoard(boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(board, for: boardID)
        mintAuthoredIsland(board, id: "answer-1")

        let workingIslands = WorkingIslandDriver(registry: registry, authoringEnabled: { true })
        let requests = RequestLog()
        let authoring = makeAuthoring(
            registry: registry, requests: requests, text: amendedSubjectDocument
        )
        let traces = TraceLog()
        let driver = FollowUpDriver(
            registry: registry, authoring: authoring, workingIslands: workingIslands,
            trace: { traces.append($0) }
        )

        let run = Self.anchoredRun(boardID: boardID, subject: "answer-1", block: "s2", on: workingIslands)
        let working = WorkingIslandDriver.islandID(for: run)
        let job = driver.lookupAnswered(run, answer: LookupAnswer(
            spoken: "The suite recompiles.", detail: "the suite recompiles every file"
        ))
        #expect(job?.islandID == "answer-1", "the answer goes into the document it was asked on")
        await authoring.wait(for: job!.id)

        #expect(board.conversationIslands().count == 2,
                "the subject and the working island — nothing was minted for the answer")

        guard case let .amend(existing, question, anchorBlockID, material) = requests.requests.first?.source
        else {
            Issue.record("expected an .amend source, got \(String(describing: requests.requests.first?.source))")
            return
        }
        #expect(existing == subjectDocument, "the model is shown the document as it stands")
        #expect(question == "why ninety seconds?", "the amendment's question is the run's brief")
        #expect(anchorBlockID == "s2")
        guard case let .lookup(detail: detail, facts: _, terms: _, units: _, mode: _,
                               promise: _, usualAnswer: _, followUps: _) = material else {
            Issue.record("expected .lookup material, got \(material)")
            return
        }
        #expect(detail == "the suite recompiles every file")

        let document = board.document["answer-1"]?.island?.document
        let text = document?.text ?? ""
        #expect(text.components(separatedBy: "\n").first == "root = Card([h, s1, s2, ans])",
                "the answer reads immediately after the block it was asked about")
        #expect(text.contains(#"ansBody = Prose("The suite recompiles all 159 test files.")"#))
        #expect(document?.amendments.count == 1)
        #expect(document?.amendments.first?.question == "why ninety seconds?")
        #expect(document?.amendments.first?.anchorBlockID == "s2")

        // The work is not folded into the subject: it stays its own island,
        // minimized, on the arrow it was drawn with at mint.
        #expect(board.document[working]?.island?.minimized == true)
        #expect(board.document[working]?.island?.document?.text.contains("w_fold = WorkFold(") == true,
                "the timeline stays on the working island rather than moving into the subject")
        #expect(!text.contains("w_worked") && !text.contains("WorkFold("), "the subject document is not folded over")
        #expect(board.conversationEdges().map(\.id) == ["edge-answer-1-\(working)"],
                "the arrow drawn at mint is the only one, and it stays")

        #expect(traces.collected.contains(
            "authoring amend subject=answer-1 block=s2 run=\(run.id.uuidString.lowercased())"
        ))
    }

    /// The subject is a promise about an island, and an island can be gone.
    /// Losing the answer would be the wrong trade, so a run whose subject is
    /// no longer on the board takes exactly the path an unanchored run takes.
    @Test("an anchored run whose subject island is gone falls back to today's path")
    @MainActor
    func anchoredRunWithAMissingSubjectFallsBack() async {
        let boardID = UUID()
        let (board, _) = makeBoard(boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(board, for: boardID)

        let workingIslands = WorkingIslandDriver(registry: registry, authoringEnabled: { true })
        let requests = RequestLog()
        let authoring = makeAuthoring(
            registry: registry, requests: requests, text: amendedSubjectDocument
        )
        let traces = TraceLog()
        let driver = FollowUpDriver(
            registry: registry, authoring: authoring, workingIslands: workingIslands,
            trace: { traces.append($0) }
        )

        // Nothing was ever minted under this id.
        let run = Self.anchoredRun(boardID: boardID, subject: "answer-gone", block: "s2", on: workingIslands)
        let working = WorkingIslandDriver.islandID(for: run)
        let job = driver.lookupAnswered(run, answer: LookupAnswer(
            spoken: "The suite recompiles.", detail: "d"
        ))
        #expect(job?.islandID == working, "the answer falls back into the island that did the work")
        await authoring.wait(for: job!.id)

        guard case .lookup = requests.requests.first?.source else {
            Issue.record("expected a .lookup source, got \(String(describing: requests.requests.first?.source))")
            return
        }
        #expect(board.document[working]?.island?.minimized != true,
                "the working island is the answer here, so it stays open")
        #expect(!traces.collected.contains { $0.hasPrefix("authoring amend subject=") })
    }

    /// A subject that is not an authored document is not a document to amend.
    /// A working island's card is a record of what an agent did, rewritten by
    /// its own driver; writing an answer into it would be writing into
    /// somebody else's document.
    @Test("an anchored run whose subject is not an authored document falls back to today's path")
    @MainActor
    func anchoredRunWithAnUnauthoredSubjectFallsBack() async {
        let boardID = UUID()
        let (board, _) = makeBoard(boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(board, for: boardID)
        _ = board.mintIsland(
            id: "working-old", type: "openui", title: "Working: something else",
            document: IslandDocument(text: subjectDocument, status: .complete,
                                     source: .activity(runID: UUID())),
            parentIslandID: nil
        )

        let workingIslands = WorkingIslandDriver(registry: registry, authoringEnabled: { true })
        let requests = RequestLog()
        let authoring = makeAuthoring(
            registry: registry, requests: requests, text: amendedSubjectDocument
        )
        let traces = TraceLog()
        let driver = FollowUpDriver(
            registry: registry, authoring: authoring, workingIslands: workingIslands,
            trace: { traces.append($0) }
        )

        let run = Self.anchoredRun(boardID: boardID, subject: "working-old", block: nil, on: workingIslands)
        let working = WorkingIslandDriver.islandID(for: run)
        let job = driver.lookupAnswered(run, answer: LookupAnswer(
            spoken: "The suite recompiles.", detail: "d"
        ))
        #expect(job?.islandID == working)
        await authoring.wait(for: job!.id)

        guard case .lookup = requests.requests.first?.source else {
            Issue.record("expected a .lookup source, got \(String(describing: requests.requests.first?.source))")
            return
        }
        #expect(board.document["working-old"]?.island?.document?.text == subjectDocument,
                "the island that was not authored is left exactly as it was")
        #expect(!traces.collected.contains { $0.hasPrefix("authoring amend subject=") })
    }

    /// The working island is folded away behind an answer, so there has to be
    /// an answer. With no credential to spend nothing is authored, and the
    /// card showing the work is the only place the run exists at all —
    /// minimizing it would leave a question, a minimized card and nothing to
    /// read.
    @Test("an anchored run that authors nothing leaves its working island open")
    @MainActor
    func anchoredRunThatAuthorsNothingKeepsItsWorkingIslandOpen() {
        let boardID = UUID()
        let (board, _) = makeBoard(boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(board, for: boardID)
        mintAuthoredIsland(board, id: "answer-1")

        let workingIslands = WorkingIslandDriver(registry: registry, authoringEnabled: { true })
        let authoring = AuthoringCoordinator(
            registry: registry, credential: { nil }, systemPrompt: "SYSTEM",
            model: { "claude-sonnet-5" }, enabled: { true },
            runner: { _, _, _, _ in .success(AuthoringRunner.Outcome(text: "x", spoken: "y", stopReason: nil)) }
        )
        authoring.trace = { _ in }
        let driver = FollowUpDriver(
            registry: registry, authoring: authoring, workingIslands: workingIslands, trace: { _ in }
        )

        let run = Self.anchoredRun(boardID: boardID, subject: "answer-1", block: "s2", on: workingIslands)
        let working = WorkingIslandDriver.islandID(for: run)
        #expect(driver.lookupAnswered(run, answer: LookupAnswer(
            spoken: "The suite recompiles.", detail: "d"
        )) == nil)
        #expect(board.document[working]?.island?.minimized != true)
        #expect(board.document["answer-1"]?.island?.document?.text == subjectDocument)
    }

    /// The work card is the only thing on the board that says the question
    /// was asked at all. An amendment that FAILS leaves the subject exactly
    /// as it stood, so folding the work away would leave a board on which
    /// nothing happened.
    @Test("an anchored answer that fails leaves the work card visible")
    @MainActor
    func anchoredAnswerThatFailsLeavesTheWorkCardVisible() async {
        let boardID = UUID()
        let (board, _) = makeBoard(boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(board, for: boardID)
        mintAuthoredIsland(board, id: "answer-1")

        let workingIslands = WorkingIslandDriver(registry: registry, authoringEnabled: { true })
        let requests = RequestLog()
        let authoring = makeAuthoring(registry: registry, requests: requests) {
            .failure(.http(status: 429, body: "slow down"))
        }
        let driver = FollowUpDriver(
            registry: registry, authoring: authoring, workingIslands: workingIslands, trace: { _ in }
        )

        let run = Self.anchoredRun(boardID: boardID, subject: "answer-1", block: "s2", on: workingIslands)
        let working = WorkingIslandDriver.islandID(for: run)
        let job = driver.lookupAnswered(run, answer: LookupAnswer(
            spoken: "The suite recompiles.", detail: "d"
        ))
        await authoring.wait(for: job!.id)

        #expect(board.document["answer-1"]?.island?.document?.text == subjectDocument,
                "the document the reader is looking at is untouched")
        #expect(board.document[working]?.island?.minimized != true,
                "the work card stays: it is the only evidence the question was asked")
    }

    /// The silent one. The model came back, kept every statement and added
    /// nothing, so nothing lands on the subject and no error is raised
    /// anywhere. Folding the work away on top of that would mean the person
    /// asked a question and watched the board show nothing at all.
    @Test("an anchored answer that lands nothing leaves the work card visible")
    @MainActor
    func anchoredAnswerThatLandsNothingLeavesTheWorkCardVisible() async {
        let boardID = UUID()
        let (board, _) = makeBoard(boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(board, for: boardID)
        mintAuthoredIsland(board, id: "answer-1")

        let workingIslands = WorkingIslandDriver(registry: registry, authoringEnabled: { true })
        let requests = RequestLog()
        // The model returns the document exactly as it was handed it: every
        // identifier kept, not one added.
        let authoring = makeAuthoring(registry: registry, requests: requests, text: subjectDocument)
        let driver = FollowUpDriver(
            registry: registry, authoring: authoring, workingIslands: workingIslands, trace: { _ in }
        )

        let run = Self.anchoredRun(boardID: boardID, subject: "answer-1", block: "s2", on: workingIslands)
        let working = WorkingIslandDriver.islandID(for: run)
        let job = driver.lookupAnswered(run, answer: LookupAnswer(
            spoken: "The suite recompiles.", detail: "d"
        ))
        await authoring.wait(for: job!.id)

        #expect(board.document["answer-1"]?.island?.document?.amendments.isEmpty == true,
                "nothing landed, so nothing is recorded")
        #expect(board.document[working]?.island?.minimized != true)
    }

    /// An island still being written is not a document to amend. Its text is
    /// empty or partial, so an amendment would be built from a document that
    /// does not exist yet and would land on top of the job still writing it.
    @Test("an island still being authored is not a subject to amend")
    @MainActor
    func streamingSubjectIsNotAmended() async {
        let boardID = UUID()
        let (board, _) = makeBoard(boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(board, for: boardID)
        _ = board.mintIsland(
            id: "answer-1", type: "openui", title: "Cold start",
            document: IslandDocument(text: "", status: .streaming,
                                     source: .authored(jobID: UUID(), model: "m")),
            parentIslandID: nil
        )

        let workingIslands = WorkingIslandDriver(registry: registry, authoringEnabled: { true })
        let requests = RequestLog()
        let authoring = makeAuthoring(
            registry: registry, requests: requests, text: amendedSubjectDocument
        )
        let traces = TraceLog()
        let driver = FollowUpDriver(
            registry: registry, authoring: authoring, workingIslands: workingIslands,
            trace: { traces.append($0) }
        )

        let run = Self.anchoredRun(boardID: boardID, subject: "answer-1", block: "s2", on: workingIslands)
        let working = WorkingIslandDriver.islandID(for: run)
        let job = driver.lookupAnswered(run, answer: LookupAnswer(
            spoken: "The suite recompiles.", detail: "d"
        ))
        #expect(job?.islandID == working, "the answer falls back into the island that did the work")
        await authoring.wait(for: job!.id)

        guard case .lookup = requests.requests.first?.source else {
            Issue.record("expected a .lookup source, got \(String(describing: requests.requests.first?.source))")
            return
        }
        #expect(board.document["answer-1"]?.island?.document?.text == "",
                "the island still being written is not touched")
        #expect(!traces.collected.contains { $0.hasPrefix("authoring amend subject=") })
    }

    /// A document whose last amendment FAILED is still a document. The failure
    /// restored every statement that was there, so it is whole and readable,
    /// and asking a second question about it has to work — the guard is about
    /// an island still being written, not about an island that once had a bad
    /// day.
    @Test("a subject whose last amendment failed still accepts a new one")
    @MainActor
    func failedSubjectIsStillAmendable() async {
        let boardID = UUID()
        let (board, _) = makeBoard(boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(board, for: boardID)
        _ = board.mintIsland(
            id: "answer-1", type: "openui", title: "Cold start",
            document: IslandDocument(text: subjectDocument,
                                     status: .failed(reason: "http 429: slow down"),
                                     source: .authored(jobID: UUID(), model: "m")),
            parentIslandID: nil
        )

        let workingIslands = WorkingIslandDriver(registry: registry, authoringEnabled: { true })
        let requests = RequestLog()
        let authoring = makeAuthoring(
            registry: registry, requests: requests, text: amendedSubjectDocument
        )
        let driver = FollowUpDriver(
            registry: registry, authoring: authoring, workingIslands: workingIslands, trace: { _ in }
        )

        let run = Self.anchoredRun(boardID: boardID, subject: "answer-1", block: "s2", on: workingIslands)
        let job = driver.lookupAnswered(run, answer: LookupAnswer(
            spoken: "The suite recompiles.", detail: "d"
        ))
        #expect(job?.islandID == "answer-1", "a failed document is still the document to amend")
        await authoring.wait(for: job!.id)

        guard case let .amend(existing, _, _, _) = requests.requests.first?.source else {
            Issue.record("expected an .amend source, got \(String(describing: requests.requests.first?.source))")
            return
        }
        #expect(existing == subjectDocument, "the text the failure restored is what the model is shown")

        let document = board.document["answer-1"]?.island?.document
        #expect(document?.text.contains(#"ansBody = Prose("The suite recompiles all 159 test files.")"#) == true)
        #expect(document?.amendments.count == 1)
        #expect(document?.status == .complete, "the answer that landed clears the old failure")
    }

    /// An anchored question asked of a document as a whole rather than of one
    /// block: the amendment still happens, the answer goes last, and the trace
    /// says so in the one word it has for "no block".
    @Test("an anchored run with no block amends the document as a whole")
    @MainActor
    func anchoredRunWithNoBlockAmendsTheWholeDocument() async {
        let boardID = UUID()
        let (board, _) = makeBoard(boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(board, for: boardID)
        mintAuthoredIsland(board, id: "answer-1")

        let workingIslands = WorkingIslandDriver(registry: registry, authoringEnabled: { true })
        let requests = RequestLog()
        let authoring = makeAuthoring(
            registry: registry, requests: requests, text: amendedSubjectDocument
        )
        let traces = TraceLog()
        let driver = FollowUpDriver(
            registry: registry, authoring: authoring, workingIslands: workingIslands,
            trace: { traces.append($0) }
        )

        let run = Self.anchoredRun(boardID: boardID, subject: "answer-1", block: nil, on: workingIslands)
        let job = driver.lookupAnswered(run, answer: LookupAnswer(
            spoken: "The suite recompiles.", detail: "d"
        ))
        #expect(job?.islandID == "answer-1")
        await authoring.wait(for: job!.id)

        #expect(traces.collected.contains(
            "authoring amend subject=answer-1 block=none run=\(run.id.uuidString.lowercased())"
        ))
        guard case let .amend(_, _, anchorBlockID, _) = requests.requests.first?.source else {
            Issue.record("expected an .amend source, got \(String(describing: requests.requests.first?.source))")
            return
        }
        #expect(anchorBlockID == nil)
        #expect(board.document["answer-1"]?.island?.document?.amendments.first?.anchorBlockID == nil)
    }

    /// Two questions anchored on one document, the second asked before the
    /// first came back. Both amendments were built from the same snapshot, so
    /// landing the second over the first would delete an answer the person
    /// asked for and leave nothing in the journal to say so. The later one
    /// takes the shape an unanchored answer has always taken: its own island,
    /// on a labelled arrow from the document it is about.
    @Test("a second amendment that lands after the first goes beside the subject, not over it")
    @MainActor
    func secondAmendmentLandsBesideTheSubject() async {
        let boardID = UUID()
        let (board, _) = makeBoard(boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(board, for: boardID)
        mintAuthoredIsland(board, id: "answer-1")

        let workingIslands = WorkingIslandDriver(registry: registry, authoringEnabled: { true })
        let requests = RequestLog()
        let traces = TraceLog()
        // Two coordinators over one board, because one coordinator has one
        // runner and this test has to say which of the two answers lands
        // first. The second is held open until the first has landed.
        let held = Release()
        let lands = makeAuthoring(
            registry: registry, requests: requests, text: amendedSubjectDocument, traces: traces
        )
        let landsSecond = makeAuthoring(registry: registry, requests: requests, traces: traces) {
            await held.wait()
            return .success(AuthoringRunner.Outcome(
                text: amendedSubjectDocument, spoken: "It is on the canvas.", stopReason: "end_turn"
            ))
        }
        let landing = FollowUpDriver(
            registry: registry, authoring: lands, workingIslands: workingIslands, trace: { _ in }
        )
        let later = FollowUpDriver(
            registry: registry, authoring: landsSecond, workingIslands: workingIslands, trace: { _ in }
        )

        let first = Self.anchoredRun(boardID: boardID, subject: "answer-1", block: "s2", on: workingIslands)
        let second = Self.anchoredRun(boardID: boardID, subject: "answer-1", block: "s2", on: workingIslands)
        // Both are dispatched before either model call comes back, so both
        // capture the subject at revision 0 — the whole shape of the defect.
        let jobA = landing.lookupAnswered(first, answer: LookupAnswer(
            spoken: "The suite recompiles.", detail: "d"
        ))
        let jobB = later.lookupAnswered(second, answer: LookupAnswer(
            spoken: "The suite recompiles.", detail: "d"
        ))
        #expect(jobA?.islandID == "answer-1")
        #expect(jobB?.islandID == "answer-1")
        await lands.wait(for: jobA!.id)
        await held.go()
        await landsSecond.wait(for: jobB!.id)

        // The first answer is still there, and it is the only amendment.
        let subject = board.document["answer-1"]?.island?.document
        #expect(subject?.amendments.count == 1)
        #expect(subject?.amendments.first?.jobID == jobA!.id.uuidString)
        #expect(subject?.text.contains(#"ansBody = Prose("The suite recompiles all 159 test files.")"#) == true)

        // The second landed on an island of its own, on an arrow from the
        // document it was asked about.
        let beside = AuthoringCoordinator.islandID(for: jobB!.id)
        #expect(board.document[beside]?.island?.document?.status == .complete)
        #expect(board.document[beside]?.island?.document?.text.contains("ansBody = Prose(") == true)
        #expect(board.document[beside]?.island?.document?.parentIslandID == "answer-1")
        #expect(board.conversationEdges().map(\.id).contains("edge-answer-1-\(beside)"))
        #expect(traces.collected.contains(
            "authoring amend superseded subject=answer-1 run=\(second.id.uuidString.lowercased())"
        ))

        // An answer that landed beside its subject is still an amendment, and
        // is recorded as one on the island it landed on. This one answered a
        // plain look-up, so it closed nothing.
        let asideDocument = board.document[beside]?.island?.document
        #expect(asideDocument?.amendments.count == 1)
        #expect(asideDocument?.amendments.first?.jobID == jobB!.id.uuidString)
        #expect(asideDocument?.amendments.first?.closedByAgent == false)
        #expect(AnswerAnnouncement.closedByAgent(in: asideDocument, forJob: jobB!.id.uuidString) == false)

        // Both answers landed, so both work cards fold away.
        #expect(board.document[WorkingIslandDriver.islandID(for: first)]?.island?.minimized == true)
        #expect(board.document[WorkingIslandDriver.islandID(for: second)]?.island?.minimized == true)
    }

    /// VOI-79's closing sentence must not depend on where an answer landed.
    /// A look-up that marked the thread complete says so through the
    /// `Amendment` its landing appends; `AnswerAnnouncement.closedByAgent`
    /// looks that amendment up by job id and answers `false` when there is
    /// none. An answer that landed BESIDE its subject wrote no amendment at
    /// all, so a closed thread went unrecorded and unsaid.
    @Test("a superseded amendment still records the thread its agent closed")
    @MainActor
    func supersededAmendmentStillRecordsAClosedThread() async {
        let boardID = UUID()
        let (board, _) = makeBoard(boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(board, for: boardID)
        mintAuthoredIsland(board, id: "answer-1")

        let workingIslands = WorkingIslandDriver(registry: registry, authoringEnabled: { true })
        let requests = RequestLog()
        let held = Release()
        let lands = makeAuthoring(registry: registry, requests: requests, text: amendedSubjectDocument)
        let landsSecond = makeAuthoring(registry: registry, requests: requests) {
            await held.wait()
            return .success(AuthoringRunner.Outcome(
                text: amendedSubjectDocument, spoken: "It is on the canvas.", stopReason: "end_turn"
            ))
        }
        let landing = FollowUpDriver(
            registry: registry, authoring: lands, workingIslands: workingIslands, trace: { _ in }
        )
        let later = FollowUpDriver(
            registry: registry, authoring: landsSecond, workingIslands: workingIslands, trace: { _ in }
        )

        let first = Self.anchoredRun(boardID: boardID, subject: "answer-1", block: "s2", on: workingIslands)
        let second = Self.anchoredRun(boardID: boardID, subject: "answer-1", block: "s2", on: workingIslands)
        let jobA = landing.lookupAnswered(first, answer: LookupAnswer(
            spoken: "The suite recompiles.", detail: "d"
        ))
        // The second agent believes it has answered everything it was given.
        let closing = LookupDebrief(
            background: "The suite recompiled every file.",
            goal: "Explain the ninety seconds.",
            changes: [.init(file: "Package.swift", why: "Six targets, one support module.", hunk: "@@ -1 +1 @@")],
            figure: nil, verified: ["read Package.swift"], notVerified: [], complete: true
        )
        let jobB = later.lookupAnswered(second, answer: LookupAnswer(
            spoken: "The suite recompiles.", detail: "d", debrief: closing
        ))
        await lands.wait(for: jobA!.id)
        await held.go()
        await landsSecond.wait(for: jobB!.id)

        let beside = AuthoringCoordinator.islandID(for: jobB!.id)
        let asideDocument = board.document[beside]?.island?.document
        #expect(asideDocument?.amendments.count == 1, "the answer beside the subject is still an amendment")
        let amendment = asideDocument?.amendments.first
        #expect(amendment?.jobID == jobB!.id.uuidString)
        #expect(amendment?.question == "why ninety seconds?")
        #expect(amendment?.anchorBlockID == "s2")
        #expect(amendment?.revision == asideDocument?.revision, "the revision this landing produced")
        #expect(amendment?.closedByAgent == true)

        // And therefore the sentence the person actually hears carries the
        // closing line, exactly as it would have inside the subject.
        #expect(AnswerAnnouncement.closedByAgent(in: asideDocument, forJob: jobB!.id.uuidString))
        var announcements = AnswerAnnouncement()
        let decision = announcements.authoringLanded(
            job: jobB!.id.uuidString, spoken: "It is on the canvas.",
            closed: AnswerAnnouncement.closedByAgent(in: asideDocument, forJob: jobB!.id.uuidString)
        )
        #expect(decision.line == "It is on the canvas. \(AnswerAnnouncement.wholePicture)")
    }

    /// The same race, with the second amendment FAILING rather than landing.
    /// Its restore is a snapshot taken before the first answer existed, so
    /// writing it back would delete that answer just as silently.
    @Test("a failed amendment does not restore a snapshot over a newer answer")
    @MainActor
    func failedAmendmentDoesNotRestoreOverANewerAnswer() async {
        let boardID = UUID()
        let (board, _) = makeBoard(boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(board, for: boardID)
        mintAuthoredIsland(board, id: "answer-1")

        let workingIslands = WorkingIslandDriver(registry: registry, authoringEnabled: { true })
        let requests = RequestLog()
        // Two drivers over one board, because one coordinator has one runner
        // and this test needs one answer that lands and one that fails — the
        // failure held open until the answer has landed.
        let held = Release()
        let lands = makeAuthoring(registry: registry, requests: requests, text: amendedSubjectDocument)
        let failsToLand = makeAuthoring(registry: registry, requests: requests) {
            await held.wait()
            return .failure(.http(status: 429, body: "slow down"))
        }
        let landing = FollowUpDriver(
            registry: registry, authoring: lands, workingIslands: workingIslands, trace: { _ in }
        )
        let failing = FollowUpDriver(
            registry: registry, authoring: failsToLand, workingIslands: workingIslands, trace: { _ in }
        )

        let first = Self.anchoredRun(boardID: boardID, subject: "answer-1", block: "s2", on: workingIslands)
        let second = Self.anchoredRun(boardID: boardID, subject: "answer-1", block: "s2", on: workingIslands)
        let jobA = landing.lookupAnswered(first, answer: LookupAnswer(
            spoken: "The suite recompiles.", detail: "d"
        ))
        let jobB = failing.lookupAnswered(second, answer: LookupAnswer(
            spoken: "The suite recompiles.", detail: "d"
        ))
        await lands.wait(for: jobA!.id)
        await held.go()
        await failsToLand.wait(for: jobB!.id)

        let subject = board.document["answer-1"]?.island?.document
        #expect(subject?.text.contains(#"ansBody = Prose("The suite recompiles all 159 test files.")"#) == true,
                "the answer that landed is not deleted by the one that failed")
        #expect(subject?.amendments.count == 1)
    }

    /// A debrief is still a debrief when the answer is an amendment: the
    /// material the model gets is the change, not the prose.
    @Test("an anchored answer carrying a debrief amends with .work material")
    @MainActor
    func anchoredDebriefAmendsWithWorkMaterial() async {
        let boardID = UUID()
        let (board, _) = makeBoard(boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(board, for: boardID)
        mintAuthoredIsland(board, id: "answer-1")

        let workingIslands = WorkingIslandDriver(registry: registry, authoringEnabled: { true })
        let requests = RequestLog()
        let authoring = makeAuthoring(
            registry: registry, requests: requests, text: amendedSubjectDocument
        )
        let driver = FollowUpDriver(
            registry: registry, authoring: authoring, workingIslands: workingIslands, trace: { _ in }
        )

        let debrief = LookupDebrief(
            background: "The helper was inline in the caller.",
            goal: "Give the helper a home of its own.",
            changes: [.init(file: "helper.swift", why: "It has to exist first.", hunk: "@@ -1 +1 @@")],
            figure: nil, verified: ["ran HelperTests"], notVerified: []
        )
        let run = Self.anchoredRun(boardID: boardID, subject: "answer-1", block: "s2", on: workingIslands)
        let job = driver.lookupAnswered(run, answer: LookupAnswer(
            spoken: "It moved the helper.", detail: "d", debrief: debrief
        ))
        await authoring.wait(for: job!.id)

        guard case let .amend(_, _, _, material) = requests.requests.first?.source else {
            Issue.record("expected an .amend source, got \(String(describing: requests.requests.first?.source))")
            return
        }
        // `detail` travels with the debrief now: the author is given the
        // whole written answer, not only its structured half.
        #expect(material == .work(debrief: debrief, units: [], detail: "d"))
    }

    /// The switch off is the whole of the old behaviour. Nothing is authored,
    /// and the working island finishes with its own status callout.
    @Test("with authoring off, nothing is authored and the working island finishes as before")
    @MainActor
    func authoringOffAuthorsNothing() {
        let boardID = UUID()
        let (board, _) = makeBoard(boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(board, for: boardID)

        let workingIslands = WorkingIslandDriver(registry: registry, authoringEnabled: { false })
        let requests = RequestLog()
        let authoring = AuthoringCoordinator(
            registry: registry, credential: { credential }, systemPrompt: "SYSTEM",
            model: { "claude-sonnet-5" }, enabled: { false },
            runner: { request, _, _, _ in
                await MainActor.run { requests.append(request) }
                return .success(AuthoringRunner.Outcome(text: "x", spoken: "y", stopReason: nil))
            }
        )
        authoring.trace = { _ in }
        let driver = FollowUpDriver(
            registry: registry, authoring: authoring, workingIslands: workingIslands, trace: { _ in }
        )

        let run = lookupRun(boardID: boardID, brief: "why is VOI-55 stubbed?")
        workingIslands.runStarted(run)
        workingIslands.runFinished(run, spoken: "Two seams are stubs.", failure: nil)
        #expect(driver.lookupAnswered(run, answer: LookupAnswer(spoken: "s", detail: "d")) == nil)

        #expect(requests.requests.isEmpty)
        #expect(authoring.jobs.isEmpty)
        let island = board.document[WorkingIslandDriver.islandID(for: run)]
        #expect(island?.island?.minimized == true)
        #expect(island?.island?.document?.text.contains(#"Callout("success", "Status", "Two seams are stubs.")"#) == true)
    }

    /// VOI-28: the rows and the vocabulary must reach the author, not stop
    /// at the answer. `detail` is prose — an author handed only `detail`
    /// cannot lay out a table it never saw.
    @Test("the answer's facts and terms reach the authoring request")
    @MainActor
    func factsAndTermsReachTheAuthor() async {
        let boardID = UUID()
        let (board, _) = makeBoard(boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(board, for: boardID)

        let requests = RequestLog()
        let authoring = makeAuthoring(registry: registry, requests: requests, text: parentDocument)
        let driver = FollowUpDriver(registry: registry, authoring: authoring, trace: { _ in })

        let run = lookupRun(boardID: boardID, brief: "show me the three tickets")
        let job = driver.lookupAnswered(run, answer: LookupAnswer(
            spoken: "Three tickets.", detail: "VOI-80, VOI-82, VOI-91.",
            facts: #"[{"id":"VOI-80","state":"Todo"}]"#,
            terms: [LookupTerm(term: "triage", explanation: "Deciding what gets worked on next.")]
        ))
        await authoring.wait(for: job!.id)

        guard case let .lookup(brief: _, detail: _, facts: facts, terms: terms, units: _,
                               mode: _, promise: _, usualAnswer: _, followUps: _)
                = requests.requests.first?.source else {
            Issue.record("expected a .lookup source, got \(String(describing: requests.requests.first?.source))")
            return
        }
        #expect(facts == #"[{"id":"VOI-80","state":"Todo"}]"#)
        #expect(terms == [LookupTerm(term: "triage", explanation: "Deciding what gets worked on next.")])
    }

    /// VOI-132, and the same reasoning one field along: the report is what
    /// the author lays out, so an author handed only `detail` is back to
    /// re-reading a paragraph to decide what it should look like.
    @Test("the answer's units reach the authoring request, in the agent's order")
    @MainActor
    func unitsReachTheAuthor() async {
        let boardID = UUID()
        let (board, _) = makeBoard(boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(board, for: boardID)

        let requests = RequestLog()
        let authoring = makeAuthoring(registry: registry, requests: requests, text: parentDocument)
        let driver = FollowUpDriver(registry: registry, authoring: authoring, trace: { _ in })

        let reported: [LookupUnit] = [
            .init(kind: .claim, title: "The chain is the system", body: "Every turn walks one chain."),
            .init(kind: .structure, title: "The processor chain",
                  nodes: [.init(id: "mic", label: "Microphone")],
                  edges: [.init(from: "mic", to: "asr", carries: "buffered audio")])
        ]
        let run = lookupRun(boardID: boardID, brief: "how does a turn work?")
        let job = driver.lookupAnswered(run, answer: LookupAnswer(
            spoken: "One chain.", detail: "d", units: reported
        ))
        await authoring.wait(for: job!.id)

        guard case let .lookup(brief: _, detail: _, facts: _, terms: _, units: units,
                               mode: _, promise: _, usualAnswer: _, followUps: _)
                = requests.requests.first?.source else {
            Issue.record("expected a .lookup source, got \(String(describing: requests.requests.first?.source))")
            return
        }
        #expect(units == reported)
    }

    // MARK: - VOI-76: a look-up whose subject is a change is a debrief

    /// The routing decision, and it is one line: the ANSWER decides, not the
    /// question. A look-up agent that filled `debrief` has decided the brief
    /// was about a specific change — a PR, a commit, a branch, a diff, a
    /// ticket's implementation — and the document it gets is the work spine
    /// rather than the free-shape island.
    @Test("a look-up answer carrying a debrief authors from .work, in the causal order it arrived in")
    @MainActor
    func aDebriefAuthorsFromWork() async {
        let boardID = UUID()
        let (board, _) = makeBoard(boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(board, for: boardID)

        let requests = RequestLog()
        let authoring = makeAuthoring(registry: registry, requests: requests, text: parentDocument)
        let driver = FollowUpDriver(registry: registry, authoring: authoring, trace: { _ in })

        let run = lookupRun(boardID: boardID, brief: "what did PR 214 change?")
        let debrief = LookupDebrief(
            background: "The helper was inline in the caller.",
            goal: "Give the helper a home of its own.",
            changes: [
                .init(file: "b_define_the_helper.swift", why: "It has to exist first.", hunk: "@@ -1 +1 @@"),
                .init(file: "a_use_the_helper.swift", why: "The caller now calls it.", hunk: "@@ -3 +3 @@")
            ],
            figure: nil, verified: ["ran HelperTests"], notVerified: []
        )
        let job = driver.lookupAnswered(run, answer: LookupAnswer(
            spoken: "It moved the helper.", detail: "d", debrief: debrief
        ))
        await authoring.wait(for: job!.id)

        guard case let .work(brief: brief, debrief: carried, units: _, detail: _, facts: _, terms: _,
                             mode: _, promise: _, usualAnswer: _, followUps: _)
                = requests.requests.first?.source else {
            Issue.record("expected a .work source, got \(String(describing: requests.requests.first?.source))")
            return
        }
        #expect(brief == "what did PR 214 change?")
        #expect(carried == debrief)
        #expect(carried.changes.map(\.file) == ["b_define_the_helper.swift", "a_use_the_helper.swift"],
                "the order the agent gave is the order the reader gets")
    }

    /// VOI-168. The report for the screen and the account of the run are
    /// one report, so the units travel with the debrief rather than being
    /// dropped the moment an answer carries one.
    @Test("a work answer carries its units to the author, and the trace counts both")
    @MainActor
    func workCarriesTheUnitsToTheAuthor() async {
        let boardID = UUID()
        let (board, _) = makeBoard(boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(board, for: boardID)

        let requests = RequestLog()
        let authoring = makeAuthoring(registry: registry, requests: requests, text: parentDocument)
        let traces = TraceLog()
        let driver = FollowUpDriver(registry: registry, authoring: authoring,
                                    trace: { traces.append($0) })

        let run = lookupRun(boardID: boardID, brief: "add a retry to the upload path")
        let units = [
            LookupUnit(kind: .claim, title: "Three tries", body: "An upload retries three times."),
            LookupUnit(kind: .caveat, title: "Not the full suite", body: "Only UploaderTests ran.")
        ]
        let debrief = LookupDebrief(
            background: "Uploader.send failed on the first network error.",
            goal: "Retry an upload three times before giving up.",
            changes: [.init(file: "RetryPolicy.swift", why: "The backoff has to exist first.",
                            hunk: "@@ -0,0 +1,9 @@")],
            figure: nil, verified: ["ran UploaderTests"], notVerified: [],
            didDo: ["wrote RetryPolicy", "routed send through it"]
        )
        let job = driver.lookupAnswered(run, answer: LookupAnswer(
            spoken: "Uploads retry three times now.", detail: "d", debrief: debrief, units: units
        ))
        await authoring.wait(for: job!.id)

        guard case let .work(brief: _, debrief: carried, units: carriedUnits, detail: _, facts: _,
                             terms: _, mode: _, promise: _, usualAnswer: _, followUps: _)
                = requests.requests.first?.source else {
            Issue.record("expected a .work source, got \(String(describing: requests.requests.first?.source))")
            return
        }
        #expect(carried == debrief)
        #expect(carriedUnits == units, "the author is handed the same report a look-up would hand it")
        #expect(traces.collected.contains("authoring as work — 1 changes, 2 units, figure none"))
    }

    /// VOI-123 fix round 1. The brief the agent carried out was a REQUEST to
    /// change something, not a question about a change somebody else made —
    /// and it still has to land on the work spine, because a change the agent
    /// made is a change, and the person who asked for it needs to know what
    /// was done before an outcome means anything.
    ///
    /// Nothing in `FollowUpDriver` reads the brief, which is exactly the
    /// point: the routing is the ANSWER's, so a work brief and a question
    /// about a PR take the same path once the agent has filled `debrief`.
    /// What makes it happen for a work brief is the rule in
    /// `LookupRunner.structuredFieldsRules` telling the agent that a brief it
    /// carried out is a change it describes the same way — pinned in
    /// `LookupRunnerTests`.
    @Test("a brief the agent carried out comes back as a debrief and lands on the work spine")
    @MainActor
    func aCarriedOutBriefAuthorsFromWork() async {
        let boardID = UUID()
        let (board, _) = makeBoard(boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(board, for: boardID)

        let requests = RequestLog()
        let authoring = makeAuthoring(registry: registry, requests: requests, text: parentDocument)
        let driver = FollowUpDriver(registry: registry, authoring: authoring, trace: { _ in })

        let run = lookupRun(boardID: boardID, brief: "add a retry to the upload path")
        let debrief = LookupDebrief(
            background: "Uploader.send failed on the first network error.",
            goal: "Retry an upload three times before giving up.",
            changes: [
                .init(file: "RetryPolicy.swift", why: "The backoff has to exist first.",
                      hunk: "@@ -0,0 +1,9 @@"),
                .init(file: "Uploader.swift", why: "send now goes through it.", hunk: "@@ -12 +12 @@")
            ],
            figure: nil, verified: ["ran UploaderTests"], notVerified: ["did not run the full suite"]
        )
        let job = driver.lookupAnswered(run, answer: LookupAnswer(
            spoken: "Uploads retry three times now.", detail: "d", debrief: debrief
        ))
        await authoring.wait(for: job!.id)

        guard case let .work(brief: brief, debrief: carried, units: _, detail: _, facts: _, terms: _,
                             mode: _, promise: _, usualAnswer: _, followUps: _)
                = requests.requests.first?.source else {
            Issue.record("""
                a brief the agent carried out must author from .work, got \
                \(String(describing: requests.requests.first?.source))
                """)
            return
        }
        #expect(brief == "add a retry to the upload path")
        #expect(carried == debrief)
        #expect(carried.changes.map(\.file) == ["RetryPolicy.swift", "Uploader.swift"],
                "the order the agent gave is the order the reader gets")
    }

    /// And the other half of the amendment: research is still research. A
    /// look-up with no debrief keeps the free-shape island under VOI-102's
    /// house rules, exactly as it did.
    @Test("a look-up answer with no debrief still authors from .lookup")
    @MainActor
    func noDebriefStillAuthorsFromLookup() async {
        let boardID = UUID()
        let (board, _) = makeBoard(boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(board, for: boardID)

        let requests = RequestLog()
        let authoring = makeAuthoring(registry: registry, requests: requests, text: parentDocument)
        let driver = FollowUpDriver(registry: registry, authoring: authoring, trace: { _ in })

        let run = lookupRun(boardID: boardID, brief: "how does the transcriber work?")
        let job = driver.lookupAnswered(run, answer: LookupAnswer(
            spoken: "It streams partials.", detail: "d"
        ))
        await authoring.wait(for: job!.id)

        guard case .lookup = requests.requests.first?.source else {
            Issue.record("expected a .lookup source, got \(String(describing: requests.requests.first?.source))")
            return
        }
    }

    /// The other half of the demo, after the owner's ruling of 2026-09-07:
    /// every interaction goes through the voice model, which decides. A click
    /// is a USER TURN, carrying the document of the island it was asked of —
    /// not a second, tool-less model call that could never reach
    /// `ConfirmationGate` or the dispatch sheet. So the driver hands the
    /// question over and authors NOTHING.
    @Test("a click with a live conversation becomes a user turn and authors nothing")
    @MainActor
    func clickBecomesAUserTurn() async {
        let boardID = UUID()
        let (board, _) = makeBoard(boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(board, for: boardID)

        let requests = RequestLog()
        let authoring = makeAuthoring(registry: registry, requests: requests, text: parentDocument)
        let turns = TurnLog()
        var signals: [(ComprehensionSignal, Anchor)] = []
        let driver = FollowUpDriver(
            registry: registry, authoring: authoring,
            record: { signal, anchor, _ in signals.append((signal, anchor)) },
            sendTurn: { question, context, islandID, blockID in
                turns.send(question, context, islandID, blockID)
            },
            trace: { _ in }
        )

        let run = lookupRun(boardID: boardID, brief: "why does it start cold?")
        let first = driver.lookupAnswered(run, answer: LookupAnswer(spoken: "s", detail: "d"))
        await authoring.wait(for: first!.id)
        let firstIsland = AuthoringCoordinator.islandID(for: first!.id)

        let second = await driver.islandAction(
            boardID: boardID, islandID: firstIsland,
            action: IslandAction(actionType: "continue_conversation", paramsJSON: "{}", message: "why:s2")
        )

        #expect(second == nil, "the voice model took the turn; the driver authors nothing")
        #expect(authoring.jobs.count == 1, "only the look-up's own island — no child island")
        #expect(requests.requests.count == 1, "no second, tool-less call to the authoring model")

        #expect(turns.turns.count == 1)
        #expect(turns.turns.first?.question == "Why Forking the parent?")
        #expect(turns.turns.first?.context.contains("Each look-up forks the parent session.") == true,
                "the voice model has never seen this island — the question alone has no antecedent")
        // VOI-54: a `why:` click is ANCHORED, so what travels is the block
        // that was clicked and not the whole card. The block id travels with
        // it, because that — not the island alone — is where the answer has
        // to land.
        #expect(turns.turns.first?.blockID == "s2")
        #expect(turns.turns.first?.context.contains("Cold start") == false,
                "an anchored turn carries its block, not every line of the document")
        // VOI-99: and WHICH island was clicked, because that is the one
        // thing this answer is certainly related to. Focus cannot stand in
        // for it — the click is made inside the island's own page, not by
        // the canvas gesture that focuses an island — so a run born this way
        // would otherwise reach `WorkingIslandDriver` with nothing to link
        // to and lose its arrow entirely.
        #expect(turns.turns.first?.islandID == firstIsland)

        // The signal is recorded on this path too: it is evidence about the
        // person, not about which model answered them. VOI-54, VOI-79: the
        // anchor is the block that was clicked, and the question text — no
        // longer needed to carry the block id — is the signal's own
        // location.
        //
        // Recorded whatever the conversation goes on to do with the turn
        // (VOI-79, review fix round 3). This is the only writer for every
        // shape of answer but one: words, a work dispatch, a dispatch the
        // person declines. The exception is a `look_up`, which comes back as a
        // run naming this same block — and there it is `lookupAnswered` that
        // stays quiet, not this. `LoopTests` drives all of those shapes
        // through the assembled chain and asserts the one row each time.
        #expect(signals.count == 1)
        #expect(signals.first?.0 == .askedAbout(location: "Why Forking the parent?"))
        #expect(signals.first?.1 == .block(islandID: firstIsland, blockID: "s2"))
    }

    /// Voice off, and the click still answers. Losing the answer because
    /// nobody was in a conversation would be the same wrong trade the signal
    /// write already refuses to make — so a `false` from `sendTurn` falls
    /// back to exactly the island-authoring path this used to always take.
    @Test("a click with no live conversation is authored directly, as it always was")
    @MainActor
    func clickWithoutAConversationFallsBackToAuthoring() async {
        let boardID = UUID()
        let (board, _) = makeBoard(boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(board, for: boardID)

        let requests = RequestLog()
        let authoring = makeAuthoring(registry: registry, requests: requests, text: parentDocument)
        let turns = TurnLog()
        turns.delivers = false
        var signals: [(ComprehensionSignal, Anchor)] = []
        let driver = FollowUpDriver(
            registry: registry, authoring: authoring,
            record: { signal, anchor, _ in signals.append((signal, anchor)) },
            sendTurn: { question, context, islandID, blockID in
                turns.send(question, context, islandID, blockID)
            },
            trace: { _ in }
        )

        let run = lookupRun(boardID: boardID, brief: "why does it start cold?")
        let first = driver.lookupAnswered(
            run, answer: LookupAnswer(spoken: "s", detail: "d")
        )
        await authoring.wait(for: first!.id)
        let firstIsland = AuthoringCoordinator.islandID(for: first!.id)

        let second = await driver.islandAction(
            boardID: boardID, islandID: firstIsland,
            action: IslandAction(actionType: "continue_conversation", paramsJSON: "{}", message: "why:s2")
        )
        #expect(turns.turns.count == 1, "the conversation is always asked first")
        #expect(second != nil)
        let secondIsland = AuthoringCoordinator.islandID(for: second!.id)

        #expect(board.document[secondIsland]?.island?.document?.parentIslandID == firstIsland)
        #expect(board.document[secondIsland]?.island?.document?.anchor
                    == IslandDocument.Anchor(islandID: firstIsland, block: "s2"))
        #expect(board.conversationEdges().contains {
            $0.id == "edge-\(firstIsland)-\(secondIsland)" && $0.edge?.edgeLabel == "Why Forking the parent?"
        }, "the arrow is labelled with the question the click asked")

        // The signal, and the block, both went where they were supposed to.
        #expect(signals.count == 1)
        #expect(signals.first?.0 == .askedAbout(location: "Why Forking the parent?"))
        #expect(signals.first?.1 == .block(islandID: firstIsland, blockID: "s2"))

        await authoring.wait(for: second!.id)
        guard case let .followUp(question, _, anchorText) = requests.requests.last?.source else {
            Issue.record("the second job was not a follow-up")
            return
        }
        #expect(question == "Why Forking the parent?")
        #expect(anchorText?.contains("Each look-up forks the parent session.") == true)
    }

    /// VOI-241 (hand run v12): with Talk off, a click is still a turn. It goes
    /// to the board's text-only pipeline, so Jev decides what it is, and
    /// nothing is authored directly.
    @Test("a click with no live conversation goes to the typed-turn lane before any direct authoring")
    @MainActor
    func clickWithoutAConversationTakesTheTypedLane() async {
        let boardID = UUID()
        let (board, _) = makeBoard(boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(board, for: boardID)
        let requests = RequestLog()
        let authoring = makeAuthoring(registry: registry, requests: requests, text: parentDocument)
        let turns = TurnLog()
        turns.delivers = false
        var typed: [(question: String, islandID: String, blockID: String?, boardID: UUID)] = []
        let driver = FollowUpDriver(
            registry: registry, authoring: authoring,
            sendTurn: { question, context, islandID, blockID in turns.send(question, context, islandID, blockID) },
            sendTypedTurn: { question, _, islandID, blockID, board in
                typed.append((question, islandID, blockID, board))
                return true
            },
            trace: { _ in }
        )
        let run = lookupRun(boardID: boardID, brief: "why does it start cold?")
        let first = driver.lookupAnswered(run, answer: LookupAnswer(spoken: "s", detail: "d"))
        await authoring.wait(for: first!.id)
        let firstIsland = AuthoringCoordinator.islandID(for: first!.id)
        let jobsBefore = requests.requests.count

        let second = await driver.islandAction(
            boardID: boardID, islandID: firstIsland,
            action: IslandAction(actionType: "continue_conversation", paramsJSON: "{}", message: "why:s2")
        )
        #expect(second == nil, "nothing is authored directly")
        #expect(typed.count == 1)
        #expect(typed.first?.question == "Why Forking the parent?")
        #expect(typed.first?.islandID == firstIsland)
        #expect(typed.first?.blockID == "s2")
        #expect(typed.first?.boardID == boardID)
        #expect(requests.requests.count == jobsBefore)
    }

    /// VOI-54, VOI-79: a follow-up chip's click has no block to point at —
    /// it is a question about the whole document — so the signal anchors on
    /// the island itself, `.document`, not on a stray block id.
    @Test("a follow-up chip's signal anchors on the document, not a block")
    @MainActor
    func chipSignalAnchorsOnDocument() async {
        let boardID = UUID()
        let (board, _) = makeBoard(boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(board, for: boardID)

        let requests = RequestLog()
        let authoring = makeAuthoring(registry: registry, requests: requests, text: parentDocument)
        let turns = TurnLog()
        var signals: [(ComprehensionSignal, Anchor)] = []
        let driver = FollowUpDriver(
            registry: registry, authoring: authoring,
            record: { signal, anchor, _ in signals.append((signal, anchor)) },
            sendTurn: { question, context, islandID, blockID in
                turns.send(question, context, islandID, blockID)
            },
            trace: { _ in }
        )

        let run = lookupRun(boardID: boardID, brief: "why does it start cold?")
        let first = driver.lookupAnswered(run, answer: LookupAnswer(spoken: "s", detail: "d"))
        await authoring.wait(for: first!.id)
        let firstIsland = AuthoringCoordinator.islandID(for: first!.id)

        _ = await driver.islandAction(
            boardID: boardID, islandID: firstIsland,
            action: IslandAction(actionType: "continue_conversation", paramsJSON: "{}", message: "What else changed?")
        )

        #expect(signals.count == 1)
        #expect(signals.first?.0 == .chose(option: "What else changed?", because: nil))
        #expect(signals.first?.1 == .document(islandID: firstIsland))

        // VOI-54: and the turn it produced says the same thing. No block to
        // land in means the whole document travels, exactly as it did before
        // anchors existed.
        #expect(turns.turns.first?.blockID == nil)
        #expect(turns.turns.first?.context.contains("Cold start") == true)
    }

    /// VOI-245 (hand run v17): one click on a follow-up question sends one
    /// turn, carrying the island it came from.
    @Test("one follow-up click sends one turn with its origin island")
    @MainActor
    func oneClickOneTurn() async {
        let boardID = UUID()
        let (board, _) = makeBoard(boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(board, for: boardID)
        let requests = RequestLog()
        let authoring = makeAuthoring(registry: registry, requests: requests, text: parentDocument)
        let turns = TurnLog()
        let driver = FollowUpDriver(
            registry: registry, authoring: authoring, record: { _, _, _ in },
            sendTurn: { question, context, islandID, blockID in turns.send(question, context, islandID, blockID) },
            trace: { _ in }
        )
        let run = lookupRun(boardID: boardID, brief: "why does it start cold?")
        let first = driver.lookupAnswered(run, answer: LookupAnswer(spoken: "s", detail: "d"))
        await authoring.wait(for: first!.id)
        let firstIsland = AuthoringCoordinator.islandID(for: first!.id)
        _ = await driver.islandAction(
            boardID: boardID, islandID: firstIsland,
            action: IslandAction(actionType: "continue_conversation", paramsJSON: "{}", message: "What else changed?")
        )
        #expect(turns.turns.count == 1)
        #expect(turns.turns.first?.islandID == firstIsland)
    }

    /// A click this router does not own reaches no model at all.
    @Test("an unrecognised action authors nothing and records nothing")
    @MainActor
    func unrecognisedActionIsInert() async {
        let boardID = UUID()
        let (board, _) = makeBoard(boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(board, for: boardID)

        let requests = RequestLog()
        let authoring = makeAuthoring(registry: registry, requests: requests, text: parentDocument)
        var recorded = 0
        let driver = FollowUpDriver(
            registry: registry, authoring: authoring,
            record: { _, _, _ in recorded += 1 }, trace: { _ in }
        )

        let job = await driver.islandAction(
            boardID: boardID, islandID: "nothing-here",
            action: IslandAction(actionType: "open_url", paramsJSON: "{}", message: "https://example.com")
        )
        #expect(job?.id == nil)
        #expect(recorded == 0)
        #expect(authoring.jobs.isEmpty)
    }

    /// Authors one island on the board and waits for it to land, so a test
    /// can say which island is "the one authored last".
    @MainActor
    private static func authorIsland(
        _ authoring: AuthoringCoordinator, boardID: UUID, title: String
    ) async -> AuthoringCoordinator.Job {
        let job = authoring.author(
            boardID: boardID,
            source: .followUp(question: title, parentDocument: "", anchorText: nil),
            title: title, parentIslandID: nil, anchor: nil
        )!
        await authoring.wait(for: job.id)
        return job
    }

    // MARK: - Round 1, T12: voice-turn islands

    private static let voiceContext = VoiceTurnContext(
        conversation: [ConversationMessage(role: .user, text: "How does the build cache work?")],
        blocks: "# PASTED\npaste keeps the image")

    @Test("an unrelated answer gets a new island, not the newest one")
    @MainActor
    func structuredAnswerUnrelatedMintsNewIsland() async throws {
        let boardID = UUID()
        let (board, _) = makeBoard(boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(board, for: boardID)
        let requests = RequestLog()
        let authoring = makeAuthoring(registry: registry, requests: requests, text: subjectDocument)
        let driver = FollowUpDriver(registry: registry, authoring: authoring, trace: { _ in })
        let existing = await Self.authorIsland(authoring, boardID: boardID, title: "Cold start")

        let structured = try #require(driver.presentStructuredAnswer(
            boardID: boardID, question: "What changes do we need for image paste?",
            detail: "Keep the image."))
        #expect(structured.islandID != existing.islandID)

        let voice = try #require(driver.presentVoiceTurn(
            boardID: boardID, question: "How does the build cache work?",
            reply: "It keys on the file hash.", context: Self.voiceContext))
        #expect(voice.islandID != existing.islandID)
        #expect(voice.islandID != structured.islandID)
        await authoring.wait(for: voice.id)
        guard case let .voiceTurn(question, outline, context) = requests.requests.last?.source else {
            Issue.record("an unrelated voice turn should author a new voice-turn island")
            return
        }
        #expect(question == "How does the build cache work?")
        #expect(outline == "It keys on the file hash.")
        #expect(context == Self.voiceContext)
    }

    @Test("a voice turn with no gist authors nothing")
    @MainActor
    func voiceTurnWithNoGistAuthorsNothing() {
        let boardID = UUID()
        let (board, _) = makeBoard(boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(board, for: boardID)
        let requests = RequestLog()
        let authoring = makeAuthoring(registry: registry, requests: requests, text: subjectDocument)
        let driver = FollowUpDriver(registry: registry, authoring: authoring, trace: { _ in })
        #expect(driver.presentVoiceTurn(boardID: boardID, question: "q", reply: "  ",
                                        context: Self.voiceContext) == nil)
        #expect(authoring.jobs.isEmpty)
    }

    /// The island is revealed when its first content renders, not when the
    /// job starts on a blank card the camera would otherwise centre.
    @Test("a new voice-turn island takes focus when its first content renders")
    @MainActor
    func voiceTurnIslandFocusesOnFirstContent() async throws {
        let boardID = UUID()
        let (board, _) = makeBoard(boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(board, for: boardID)
        let requests = RequestLog()
        let focused = FocusLog()
        let release = Release()
        let authoring = makeAuthoring(registry: registry, requests: requests) {
            await release.wait()
            return .success(AuthoringRunner.Outcome(
                text: subjectDocument, spoken: "It is on the canvas.", stopReason: "end_turn"))
        }
        let driver = FollowUpDriver(registry: registry, authoring: authoring, trace: { _ in },
                                    focusIsland: { focused.append($0, $1) })

        let job = try #require(driver.presentVoiceTurn(
            boardID: boardID, question: "How does the build cache work?",
            reply: "It keys on the file hash.", context: Self.voiceContext))
        #expect(focused.ids.isEmpty, "nothing to look at yet")
        await release.go()
        await authoring.wait(for: job.id)
        #expect(focused.ids.map(\.1) == [job.islandID])
    }
}

/// VOI-176, rule 5: the hacker's result lands on the same drawing.
///
/// The end of the loop the ticket describes — question, drawn plan,
/// adjustments, "implement it", result. Without this the answer comes back as
/// a document beside the whiteboard and the plan still reads as a plan, with
/// nothing on it to say which steps exist now.
@Suite("The report lands on the drawn plan (VOI-176)")
struct PlanOutcomeWiringTests {
    @Test("a debrief for a brief that carried a sealed plan annotates the nodes it names")
    @MainActor
    func annotatesTheNodes() async {
        let boardID = UUID()
        let (board, _) = makeBoard(boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(board, for: boardID)

        // The plan, drawn the way a design-lane turn draws it.
        let drawn = DrawPlanner.plan([
            DrawOperation(op: "create_node", id: "paste", label: "accept images"),
            DrawOperation(op: "create_node", id: "classify", label: "classify the image"),
            DrawOperation(op: "connect", from: "paste", to: "classify"),
        ], in: board.document, layout: LayeredLayout())
        _ = board.applyModelWriteBatch(drawn.writes)

        let requests = RequestLog()
        let authoring = makeAuthoring(registry: registry, requests: requests, text: parentDocument)
        let driver = FollowUpDriver(registry: registry, authoring: authoring, trace: { _ in })

        let run = lookupRun(boardID: boardID, brief: """
            implement the plan on the whiteboard

            Plan, as drawn:
            1. accept images; depends on: none.
            2. classify the image; depends on: accept images.
            """)
        let answer = LookupAnswer(
            spoken: "Done.", detail: "",
            debrief: LookupDebrief(
                background: "", goal: "",
                changes: [.init(file: "Sources/CanvasCore/PasteHandler.swift",
                                why: "paste: accept image data", hunk: "")],
                verified: ["the paste tests pass"],
                didDo: ["paste: added the image branch"]
            )
        )
        _ = driver.lookupAnswered(run, answer: answer)

        let notes = board.document.objects.values.filter { $0.kind == .note && $0.parentID == "paste" }
        #expect(notes.count == 1, "the node the report names carries its outcome")
        #expect(notes.first?.label?.contains("added the image branch") == true)
        #expect(board.document.objects.values.contains { $0.kind == .note && $0.parentID == "classify" } == false,
                "the step the run never reached is left alone")
    }

    @Test("a brief with no sealed plan writes nothing onto the whiteboard")
    @MainActor
    func leavesAnUnsealedRunAlone() async {
        let boardID = UUID()
        let (board, _) = makeBoard(boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(board, for: boardID)
        let drawn = DrawPlanner.plan([DrawOperation(op: "create_node", id: "paste", label: "accept images")],
                                     in: board.document, layout: LayeredLayout())
        _ = board.applyModelWriteBatch(drawn.writes)

        let requests = RequestLog()
        let authoring = makeAuthoring(registry: registry, requests: requests, text: parentDocument)
        let driver = FollowUpDriver(registry: registry, authoring: authoring, trace: { _ in })
        _ = driver.lookupAnswered(
            lookupRun(boardID: boardID, brief: "how does the paste path work"),
            answer: LookupAnswer(
                spoken: "It reads the pasteboard.", detail: "",
                debrief: LookupDebrief(background: "", goal: "",
                                              didDo: ["paste: read the paste handler"])
            )
        )
        // The answer still gets its island — that is unchanged. What must
        // not happen is a note appearing on a plan this run never carried.
        #expect(board.document.objects.values.filter { $0.kind == .note }.isEmpty)
        #expect(board.document["paste"]?.label == "accept images", "the node is untouched")
    }
}

// MARK: - Media: the agent's intent, Jev, or the local judge (VOI-194)

/// Records every question put to Jev, and answers each with `answers`.
private final class JevLog: @unchecked Sendable {
    private let lock = NSLock()
    private var _requests: [JevMediaRequest] = []
    let answers: JevMediaAnswers?
    init(answers: JevMediaAnswers?) { self.answers = answers }
    var requests: [JevMediaRequest] { lock.lock(); defer { lock.unlock() }; return _requests }
    func ask(_ request: JevMediaRequest) -> JevMediaAnswers? {
        lock.lock(); _requests.append(request); lock.unlock()
        return answers
    }
}

private final class RenderCount: @unchecked Sendable {
    private let lock = NSLock()
    private var _count = 0
    var count: Int { lock.lock(); defer { lock.unlock() }; return _count }
    func increment() { lock.lock(); _count += 1; lock.unlock() }
}

@Suite("FollowUpDriver media")
struct FollowUpDriverMediaTests {

    private static let journey = LookupUnit(
        kind: .sequence, title: "The request journey", body: "The queue holds the request.",
        evidence: ["Sources/Queue.swift:40"], shape: .elapsed)
    private static let answerUnit = LookupUnit(
        kind: .claim, title: "The short answer", body: "Requests wait.", evidence: ["Sources/Queue.swift:10"])

    @MainActor
    private static func harness(jev: JevLog, renders: RenderCount, traces: TraceLog)
        -> (FollowUpDriver, AuthoringCoordinator, BoardCanvasCoordinator, UUID) {
        let boardID = UUID()
        let (board, _) = makeBoard(boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(board, for: boardID)
        let authoring = AuthoringCoordinator(
            registry: registry,
            credential: { credential },
            systemPrompt: "SYSTEM",
            model: { "claude-sonnet-5" },
            enabled: { true },
            videoRenderer: { _ in
                renders.increment()
                return .failure(.failed("test renderer"))
            },
            runner: { _, _, _, _ in
                .success(AuthoringRunner.Outcome(text: parentDocument, spoken: "On the canvas.",
                                                 stopReason: "end_turn"))
            }
        )
        authoring.trace = { _ in }
        let driver = FollowUpDriver(registry: registry, authoring: authoring,
                                    askJev: { jev.ask($0) }, trace: { traces.append($0) })
        return (driver, authoring, board, boardID)
    }

    @Test("an answer that asked for a medium is honoured without asking Jev")
    @MainActor
    func agentIntentSkipsJev() async {
        let jev = JevLog(answers: JevMediaAnswers(videoHelps: 1, section: "unit_0", sectionConfidence: 1))
        let renders = RenderCount(), traces = TraceLog()
        let (driver, authoring, board, boardID) = Self.harness(jev: jev, renders: renders, traces: traces)
        defer { withExtendedLifetime(board) {} }
        let job = driver.lookupAnswered(lookupRun(boardID: boardID, brief: "how?"), answer: .init(
            spoken: "s", detail: "d", units: [Self.journey],
            media: .init(kind: .none, reason: "Text is enough.")))!
        await authoring.wait(for: job.id)
        await driver.waitForMedia(jobID: job.id)

        #expect(jev.requests.isEmpty)
        #expect(renders.count == 0)
        #expect(traces.collected.contains { $0.hasPrefix("media source=agent decision=noVideo renderer=yes") })
    }

    @Test("an answer with no section a video could be made of never asks Jev")
    @MainActor
    func noCandidatesSkipsJev() async {
        let jev = JevLog(answers: JevMediaAnswers(videoHelps: 1, section: "unit_0", sectionConfidence: 1))
        let renders = RenderCount(), traces = TraceLog()
        let (driver, authoring, board, boardID) = Self.harness(jev: jev, renders: renders, traces: traces)
        defer { withExtendedLifetime(board) {} }
        let job = driver.lookupAnswered(lookupRun(boardID: boardID, brief: "what?"), answer: .init(
            spoken: "s", detail: "d",
            units: [.init(kind: .table, title: "Limits", evidence: ["a.swift:1"], columns: ["n"], rows: [["1"]])]))!
        await authoring.wait(for: job.id)
        await driver.waitForMedia(jobID: job.id)

        #expect(jev.requests.isEmpty)
        #expect(renders.count == 0)
        #expect(traces.collected.contains { $0.hasPrefix("media source=local decision=noVideo") })
    }

    @Test("with no intent, authoring starts without a video and Jev's pick is attached when it lands")
    @MainActor
    func jevPickIsAttached() async {
        let jev = JevLog(answers: JevMediaAnswers(videoHelps: 0.8, section: "unit_1", sectionConfidence: 0.9))
        let renders = RenderCount(), traces = TraceLog()
        let (driver, authoring, board, boardID) = Self.harness(jev: jev, renders: renders, traces: traces)
        let job = driver.lookupAnswered(lookupRun(boardID: boardID, brief: "how does a request travel?"), answer: .init(
            spoken: "It queues first.", detail: "d", units: [Self.answerUnit, Self.journey]))!
        await authoring.wait(for: job.id)
        await driver.waitForMedia(jobID: job.id)
        await authoring.waitForVideo(jobID: job.id)

        #expect(jev.requests.count == 1)
        #expect(jev.requests.first?.brief == "how does a request travel?")
        #expect(jev.requests.first?.agentSummary == "It queues first.")
        #expect(jev.requests.first?.candidates.map(\.unit.title) == ["The short answer", "The request journey"])
        #expect(renders.count == 1)
        let text = board.document[job.islandID]?.island?.document?.text ?? ""
        #expect(text.contains("intuitionVideo = Video(\"The request journey\""))
        #expect(traces.collected.contains { $0.hasPrefix("media source=jev decision=pending renderer=yes") })
        #expect(traces.collected.contains {
            $0.hasPrefix("media landed source=jev decision=intuitionVideo section=The request journey")
                && $0.contains("attached=yes")
        })
    }

    @Test("Jev declining leaves the island without a video")
    @MainActor
    func jevDeclineAttachesNothing() async {
        let jev = JevLog(answers: JevMediaAnswers(videoHelps: 0.1, section: nil, sectionConfidence: nil))
        let renders = RenderCount(), traces = TraceLog()
        let (driver, authoring, board, boardID) = Self.harness(jev: jev, renders: renders, traces: traces)
        let job = driver.lookupAnswered(lookupRun(boardID: boardID, brief: "how?"), answer: .init(
            spoken: "s", detail: "d", units: [Self.journey]))!
        await authoring.wait(for: job.id)
        await driver.waitForMedia(jobID: job.id)

        #expect(jev.requests.count == 1)
        #expect(renders.count == 0)
        #expect(board.document[job.islandID]?.island?.document?.text.contains("intuitionVideo") == false)
        #expect(traces.collected.contains { $0.hasPrefix("media landed source=jev decision=noVideo") && $0.contains("attached=no") })
    }
}

// MARK: - VOI-230 C: placement comes from the plan

@Suite("FollowUpDriver — plan placement (VOI-230)")
struct FollowUpDriverPlacementTests {

    private static let context = VoiceTurnContext(
        conversation: [ConversationMessage(role: .user, text: "Does the parser suite cache anything?")],
        blocks: "# PASTED\nnone")

    @MainActor
    private static func harness() -> (FollowUpDriver, AuthoringCoordinator, BoardCanvasCoordinator, UUID,
                                      RequestLog) {
        let boardID = UUID()
        let (board, _) = makeBoard(boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(board, for: boardID)
        let requests = RequestLog()
        // An amendment that adds a section, so an amend writes something.
        let authoring = makeAuthoring(registry: registry, requests: requests, text: amendedSubjectDocument)
        let driver = FollowUpDriver(registry: registry, authoring: authoring, trace: { _ in })
        return (driver, authoring, board, boardID, requests)
    }

    @Test("placement newIsland mints even when the question matches an island on the board")
    @MainActor
    func newIslandMintsOverAMatchingSubject() async throws {
        let (driver, authoring, board, boardID, requests) = Self.harness()
        mintAuthoredIsland(board, id: "subject")
        board.host(for: "subject").handle(inbound: .selection(blockID: "s1", text: "The model loads."))

        let job = try #require(driver.presentVoiceTurn(
            boardID: boardID, question: "Does the parser suite cache anything?",
            reply: "No, it recompiles every file.", context: Self.context, placement: .newIsland))
        #expect(job.islandID != "subject", "the plan said new island; the selection does not override it")
        await authoring.wait(for: job.id)
        guard case .voiceTurn = requests.requests.last?.source else {
            Issue.record("a new island is authored from the voice turn")
            return
        }
        #expect(board.contextMirror.subjectIslandID == job.islandID,
                "the island this voice turn minted is the next turn's subject")
    }

    @Test("placement amend(X) amends X, at the block the address names")
    @MainActor
    func amendAmendsTheNamedIsland() async throws {
        let (driver, authoring, board, boardID, requests) = Self.harness()
        mintAuthoredIsland(board, id: "subject")
        mintAuthoredIsland(board, id: "other")

        let job = try #require(driver.presentVoiceTurn(
            boardID: boardID, question: "How does the build cache work?",
            reply: "It keys on the file hash.", context: Self.context,
            placement: .amend(Address(surface: "other", part: "s2"))))
        #expect(job.islandID == "other")
        await authoring.wait(for: job.id)
        guard case let .amend(_, _, anchorBlockID, .voiceTurn) = requests.requests.last?.source else {
            Issue.record("amend(X) amends with voice-turn material")
            return
        }
        #expect(anchorBlockID == "s2")
        #expect(board.contextMirror.subjectIslandID == "other")
    }

    @Test("placement none presents nothing")
    @MainActor
    func noneStartsNoJob() {
        let (driver, authoring, board, boardID, _) = Self.harness()
        mintAuthoredIsland(board, id: "subject")
        let job = driver.presentVoiceTurn(
            boardID: boardID, question: "Does the parser suite cache anything?",
            reply: "No.", context: Self.context, placement: Decide.Placement.none)
        #expect(job?.id == nil)
        #expect(authoring.jobs.isEmpty)
    }

    @Test("a voice turn's island becomes the subject only once its write succeeded")
    @MainActor
    func subjectOnlyAfterASuccessfulWrite() async throws {
        let boardID = UUID()
        let (board, _) = makeBoard(boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(board, for: boardID)
        let authoring = makeAuthoring(registry: registry, requests: RequestLog()) {
            .failure(.http(status: 500, body: "down"))
        }
        let driver = FollowUpDriver(registry: registry, authoring: authoring, trace: { _ in })
        let job = try #require(driver.presentVoiceTurn(
            boardID: boardID, question: "How does the build cache work?",
            reply: "It keys on the file hash.", context: Self.context, placement: .newIsland))
        await authoring.wait(for: job.id)
        #expect(board.contextMirror.subjectIslandID == nil, "a failed write leaves no subject")
    }

    @Test("an amend address naming a block the document does not have anchors nothing")
    @MainActor
    func amendWithAnUnknownBlockHasNoAnchor() async throws {
        let (driver, authoring, board, boardID, requests) = Self.harness()
        mintAuthoredIsland(board, id: "other")
        let job = try #require(driver.presentVoiceTurn(
            boardID: boardID, question: "How does the build cache work?",
            reply: "It keys on the file hash.", context: Self.context,
            placement: .amend(Address(surface: "other", part: "nope"))))
        #expect(job.islandID == "other")
        await authoring.wait(for: job.id)
        guard case let .amend(_, _, anchorBlockID, _) = requests.requests.last?.source else {
            Issue.record("amend(X) amends")
            return
        }
        #expect(anchorBlockID == nil)
    }

    @Test("no placement keeps today's matching: a selected island is amended")
    @MainActor
    func nilPlacementKeepsMatching() async throws {
        let (driver, authoring, board, boardID, _) = Self.harness()
        mintAuthoredIsland(board, id: "subject")
        board.host(for: "subject").handle(inbound: .selection(blockID: "s1", text: "The model loads."))
        let job = try #require(driver.presentVoiceTurn(
            boardID: boardID, question: "Does the parser suite cache anything?",
            reply: "No, it recompiles every file.", context: Self.context))
        #expect(job.islandID == "subject")
        await authoring.wait(for: job.id)
    }
}

/// Architecture pack: the pack's sketch field is drawn on the sketch when the
/// deep run writes it, and its section is not rewritten by the island author.
@Suite("FollowUpDriver sketch field", .serialized)
struct FollowUpDriverSketchFieldTests {

    @Test("the sketch field is drawn and not sent to the author")
    @MainActor
    func sketchFieldNotSentToAuthor() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Resources/PresentationSkills/architecture")
        let skill = try PresentationSkill.load(folder: root, layer: .builtIn)
        PresentationSkillRegistry.shared.loadAtLaunch(
            builtInRoot: root.deletingLastPathComponent(),
            home: FileManager.default.temporaryDirectory.appendingPathComponent("no-home-\(UUID().uuidString)"))
        let boardID = UUID()
        let (board, _) = makeBoard(boardID)
        let registry = CanvasCoordinatorRegistry()
        registry.register(board, for: boardID)
        let driver = FollowUpDriver(registry: registry, authoring: makeAuthoring(registry: registry, requests: RequestLog(),
                                                                                 text: parentDocument),
                                    trace: { _ in })
        var drawn: [[DrawOperation]] = []
        driver.drawSketch = { id, ops, _ in if id == boardID { drawn.append(ops) } }
        let subject = "arch-\(UUID().uuidString)"
        GeneralPlanStore.shared.open(subject: subject, board: boardID, skill: skill, mode: .island)
        let run = lookupRun(boardID: boardID, brief: "map it")
        let block = "```plan-field system_map\n"
            + #"{"layers":[{"id":"ui","name":"UI","purpose":"p"}],"nodes":[{"id":"app","label":"App","layer":"ui","kind":"entry"}],"edges":[]}"#
            + "\n```\n```plan-field start_here\n[{\"path\":\"a\",\"reason\":\"b\"}]\n```\n"
        driver.twoWayRunText(run, text: block, subject: subject, boardID: boardID)
        #expect(drawn.count == 1)
        #expect(drawn.first?.contains { $0.id == "app" && $0.op == DrawOperation.createNode } == true)
        let pending = driver.deepRuns[run.id]?.pending ?? []
        #expect(!pending.contains("map"))
        #expect(pending.contains("start-here"))
    }
}
