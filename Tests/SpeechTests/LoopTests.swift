import Foundation
import Testing
@testable import Base
@testable import Runtime
@testable import KnowledgeBase
@testable import Perceive
@testable import Decide
@testable import Compose
@testable import Stage
@testable import Work
@testable import TestSupport

// — the loop, end to end.

@Suite("the loop, end to end (VOI-79)")
struct LoopTests {

    // MARK: - The document the questions are asked of

    /// A landed answer already on the board, with three blocks a reader can point at.
    static let subjectDocument = """
    root = Card([h, s2, s4, s6])
    h = CardHeader("PR 22 — anchored amendments", "What the change does")
    s2 = SectionItem("s2", "The race", [s2body])
    s2body = Prose("Two amendments on one document can land out of order.")
    s4 = SectionItem("s4", "The repair", [s4body])
    s4body = Prose("The model is asked to keep every identifier it was given.")
    s6 = SectionItem("s6", "The fold", [s6body])
    s6body = Prose("The work card folds away once the answer lands.")
    """

    // MARK: - The three faked seams

    /// A transcriber that confirms a different sentence each turn.
    actor QueuedTranscriber: StreamingTranscribing {
        private var confirmations: [String]
        init(_ confirmations: [String]) { self.confirmations = confirmations }
        func append(_ audio: CapturedAudio) async throws {}
        func volatileTranscript() async -> String { "" }
        func confirmTranscript() async throws -> String {
            confirmations.isEmpty ? "" : confirmations.removeFirst()
        }
        func reset() async {}
    }

    /// Replays one scripted SSE body per request, in order, repeating the last once the script runs out.
    final class ScriptedSender: VoiceStreaming, @unchecked Sendable {
        private let lock = NSLock()
        private var bodies: [String]
        private var last: String

        init(_ bodies: [String]) {
            self.bodies = bodies
            self.last = bodies.last ?? ""
        }

        func stream(_ request: HTTPRequest) -> AsyncThrowingStream<String, Error> {
            lock.lock()
            let body = bodies.isEmpty ? last : bodies.removeFirst()
            lock.unlock()
            return AsyncThrowingStream { continuation in
                for line in body.split(separator: "\n", omittingEmptySubsequences: false) {
                    continuation.yield(String(line))
                }
                continuation.finish()
            }
        }
    }

    /// The voice model answering one turn with a `look_up` call carrying `brief`.
    static func lookUpBody(brief: String) -> String {
        """
        event: content_block_start
        data: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}

        event: content_block_delta
        data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Let me find out."}}

        event: content_block_stop
        data: {"type":"content_block_stop","index":0}

        event: content_block_start
        data: {"type":"content_block_start","index":1,"content_block":{"type":"tool_use","id":"toolu_1","name":"send_to_session","input":{}}}

        event: content_block_delta
        data: {"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":"{\\"brief\\": \\"\(brief)\\"}"}}

        event: content_block_stop
        data: {"type":"content_block_stop","index":1}

        event: message_delta
        data: {"type":"message_delta","delta":{"stop_reason":"tool_use"}}

        event: message_stop
        data: {"type":"message_stop"}

        """
    }

    /// The voice model answering one turn by sending WORK to the session instead of looking anything up.
    static func dispatchBody(brief: String) -> String {
        """
        event: content_block_start
        data: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}

        event: content_block_delta
        data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"I'll get that done."}}

        event: content_block_stop
        data: {"type":"content_block_stop","index":0}

        event: content_block_start
        data: {"type":"content_block_start","index":1,"content_block":{"type":"tool_use","id":"toolu_2","name":"send_to_session","input":{}}}

        event: content_block_delta
        data: {"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":"{\\"brief\\": \\"\(brief)\\", \\"understood\\": \\"the race in PR 22\\"}"}}

        event: content_block_stop
        data: {"type":"content_block_stop","index":1}

        event: message_delta
        data: {"type":"message_delta","delta":{"stop_reason":"tool_use"}}

        event: message_stop
        data: {"type":"message_stop"}

        """
    }

    /// Answers every confirmation the same way.
    actor ScriptedClassifier: ConfirmationClassifying {
        private let decision: ConfirmationDecision
        init(_ decision: ConfirmationDecision) { self.decision = decision }
        func classify(brief: String, reply: String) async throws -> ConfirmationDecision { decision }
    }

    // MARK: - The obedient authoring model

    /// What the model was given to write from, as one line of prose.
    static func materialText(_ material: AuthoringRunner.Request.Material) -> String {
        switch material {
        case let .lookup(detail: detail, facts: _, terms: _, units: _, mode: _, promise: _,
                         usualAnswer: _, followUps: _): detail
        case let .work(debrief: debrief, units: _, detail: _, facts: _, terms: _, mode: _,
                       promise: _, usualAnswer: _, followUps: _): debrief.goal
        case let .voiceTurn(outline: outline, context: _): outline
        }
    }

    /// The same thing for a job that MINTS rather than amends, whose material arrives as part of the source.
    static func sourceText(_ source: AuthoringRunner.Request.Source) -> String {
        switch source {
        case let .lookup(brief: _, detail: detail, facts: _, terms: _, units: _, mode: _,
                         promise: _, usualAnswer: _, followUps: _): detail
        case let .work(brief: _, debrief: debrief, units: _, detail: _, facts: _, terms: _,
                       mode: _, promise: _, usualAnswer: _, followUps: _): debrief.goal
        case let .followUp(question, _, _): question
        case let .amend(_, _, _, material): materialText(material)
        case let .voiceTurn(question: _, outline: outline, context: _): outline
        }
    }

    /// What a model that followed house rule 10 returns for an amendment: every existing statement and
    /// identifier kept, two new statements, the first of them named in the root's row immediately after the
    /// anchored block.
    static func obedientAmendment(
        existing: String, anchorBlockID: String?, answerID: String, title: String, body: String
    ) -> String {
        var lines = existing.components(separatedBy: "\n")
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        if let root = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix("root =") }) {
            lines[root] = naming(answerID, after: anchorBlockID, inRootLine: lines[root])
        }
        lines.append("\(answerID) = SectionItem(\"\(answerID)\", \"\(title)\", [\(answerID)Body])")
        lines.append("\(answerID)Body = Prose(\"\(body)\")")
        return lines.joined(separator: "\n")
    }

    /// `id` inserted into a `root = Card([...])` row right after `anchor`, or appended when there is no
    /// anchor to follow.
    static func naming(_ id: String, after anchor: String?, inRootLine line: String) -> String {
        guard let open = line.firstIndex(of: "["), let close = line.lastIndex(of: "]") else { return line }
        var ids = line[line.index(after: open)..<close]
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        if let anchor, let at = ids.firstIndex(of: anchor) {
            ids.insert(id, at: ids.index(after: at))
        } else {
            ids.append(id)
        }
        return String(line[...open]) + ids.joined(separator: ", ") + String(line[close...])
    }

    /// The board's checkout.
    static let repoPath = "/tmp"

    /// The question text off a recorded `.askedAbout` row, or `nil` for any other row — which is what a later
    /// reader's query reads.
    static func question(of signal: RecordedSignal) -> String? {
        guard case let .known(.askedAbout(location)) = signal.outcome else { return nil }
        return SignalLedger.askedQuestion(in: location)
    }

    /// A standalone document — what the authoring model returns for the unanchored fourth question, which
    /// mints rather than amends.
    static func mintedAnswer(detail: String) -> String {
        """
        root = Card([uh, u1])
        uh = CardHeader("What else changed", "The rest of PR 22")
        u1 = SectionItem("u1", "The settings rows", [u1body])
        u1body = Prose("\(detail)")
        """
    }

    // MARK: - One round of the loop

    /// One question, and everything it is answered with.
    struct Round: Sendable {
        /// The block the person highlights before speaking, or `nil` for a question asked with nothing selected.
        let block: String?
        /// The text of that highlight, as the page reports it.
        let selectedText: String?
        /// What is said aloud.
        let said: String
        /// The brief the voice model's `look_up` call carries.
        let brief: String
        /// The identifier the authoring model gives its answer.
        let answerID: String
        let answerTitle: String
        let answerBody: String
        /// The one sentence the authored document says aloud.
        let spoken: String
        /// `true` for a round whose look-up agent reports the thread finished (`Debrief.complete`).
        let closes: Bool
    }

    static let rounds: [Round] = [
        Round(block: "s2", selectedText: "Two amendments on one document can land out of order.",
              said: "does that race actually happen?",
              brief: "does the amendment race in PR 22 actually happen?",
              answerID: "a1", answerTitle: "When it happens",
              answerBody: "Only when a second question lands before the first answer.",
              spoken: "Only when the second question beats the first answer.", closes: false),
        Round(block: "s4", selectedText: "The model is asked to keep every identifier it was given.",
              said: "what happens when the model drops one?",
              brief: "what does PR 22 do when the model drops an identifier?",
              answerID: "a2", answerTitle: "When it drops one",
              answerBody: "The previous text is taken and the new statements are grafted on.",
              spoken: "The previous text is kept and the new statements are grafted on.", closes: false),
        Round(block: "s6", selectedText: "The work card folds away once the answer lands.",
              said: "is that everything?",
              brief: "is that the whole of PR 22?",
              answerID: "a3", answerTitle: "What is left",
              answerBody: "Nothing: the fold is the last piece of the change.",
              spoken: "The fold is the last piece.", closes: true),
    ]

    /// The spoken answer to a confirmation, as a round: the only field that matters is `said`, which is what
    /// the ASR confirms when the person replies to the question a work dispatch is held for.
    static let answeredAloud = Round(
        block: "s2", selectedText: nil,
        said: "yes, go ahead",
        brief: "fix the amendment race in PR 22",
        answerID: "w1", answerTitle: "Unused", answerBody: "Unused",
        spoken: "Unused", closes: false)

    /// The unanchored fourth question — the negative half of the rule.
    static let fourth = Round(
        block: nil, selectedText: nil,
        said: "what else changed in that pull request?",
        brief: "what else changed in PR 22?",
        answerID: "u1", answerTitle: "The settings rows",
        answerBody: "Six configs moved into the database.",
        spoken: "The rest of the change is on a card of its own.", closes: false)

    // MARK: - The rig

    /// Everything `AppModel` wires, wired the same way, with the three faked seams and nothing else replaced.
    @MainActor
    final class Rig {
        let boardID: UUID
        let sessionID: String
        let subjectIslandID: String
        let board: BoardCanvasCoordinator
        let registry: CanvasCoordinatorRegistry
        let lookups: LookupCoordinator
        let workingIslands: WorkingIslandDriver
        let authoring: AuthoringCoordinator
        let followUps: FollowUpDriver
        let dispatcher: BoardDispatcher
        /// The ledger every comprehension signal this loop writes lands in, and the query surface a later
        /// reader reads back through.
        let signals: SignalLedger
        /// What `VoiceModel.sendUserTurn` does for a click: puts the turn into the same pipeline a spoken one enters.
        let turnSender: TurnSender
        var announcements = AnswerAnnouncement()
        let pipeline: ScriptedPipeline
        let gateTraces: TraceBox
        let driverTraces: TraceBox
        private let requests: RequestBox

        /// Every sentence the person would have heard, in order — the end of the loop as an ear experiences it.
        private(set) var spokenLines: [String] = []
        /// The app's run-event observer, as `AppModel` registers it.
        private var runEvents: RunEventSpy?
        private var outcomes: IslandOutcomeSpy?
        /// Every brief that reached the dispatcher, look-up or work.
        fileprivate(set) var confirmed: [ConfirmedBrief] = []
        /// Every authoring job that has landed, newest last.
        private(set) var landed: [AuthoringCoordinator.Job] = []

        /// `replies` overrides what the voice model says to each turn — one scripted SSE body per turn,
        /// defaulting to a `send_to_session` carrying each round's brief.
        init(rounds: [Round],
             replies: [String]? = nil,
             decides: (any ConfirmationClassifying)? = nil,
             policy: DispatchPolicy = .confirmWrites,
             router: any VoiceTurnRouting = PipelineTopologyTests.WorkRouter()) async {
            // Every stored property is assigned from a local, because none of them can be read through `self`
            // until all of them are set.
            let boardID = UUID()
            let sessionID = "sess-loop"
            let subjectIslandID = "answer-1"
            let registry = CanvasCoordinatorRegistry()
            let board = BoardCanvasCoordinator(
                boardID: boardID, sessionID: sessionID, events: [],
                appendEvent: { _ in }, narrationSink: { _ in }, sendToPage: { _, _ in },
                clock: SilentClock()
            )
            registry.register(board, for: boardID)

            // The subject: an authored answer already on the board, which is what an anchored question is asked OF.
            _ = board.mintIsland(
                id: subjectIslandID, type: "openui", title: "PR 22",
                document: IslandDocument(
                    text: LoopTests.subjectDocument, status: .complete,
                    source: .authored(jobID: UUID(), model: "claude-sonnet-5")
                ),
                parentIslandID: nil
            )

            // `BoardCanvasScreen`'s own wiring: every selection change is pushed to the registry mirror,
            // which is the only thing the pipeline's per-turn selection closure can read.
            board.onSelectionChanged = { [weak board] in
                guard let board else { return }
                registry.updateSelection(
                    anchor: board.selectedAnchor, text: board.selectedTextForTurn,
                    sketch: board.sketchSelectionForPrompt, for: boardID
                )
            }

            let workingIslands = WorkingIslandDriver(registry: registry, authoringEnabled: { true })

            // The authoring model.
            let requests = RequestBox()
            let script = RoundScript(rounds)
            let driverTraces = TraceBox()
            let gateTraces = TraceBox()
            let authoring = AuthoringCoordinator(
                registry: registry,
                credential: { VoiceCredential(kind: .anthropicAPIKey, token: "test-token") },
                systemPrompt: "SYSTEM",
                model: { "claude-sonnet-5" },
                enabled: { true },
                runner: { request, _, _, _ in
                    requests.note(request)
                    guard case let .amend(existing, _, anchorBlockID, material) = request.source else {
                        let round = script.forBrief(of: request.source)
                        return .success(AuthoringRunner.Outcome(
                            text: LoopTests.mintedAnswer(detail: LoopTests.sourceText(request.source)),
                            spoken: round?.spoken ?? "It is on the canvas.", stopReason: "end_turn"))
                    }
                    guard let round = script.forAnchor(anchorBlockID) else {
                        Issue.record("no scripted round for anchor \(anchorBlockID ?? "none")")
                        return .failure(.empty("no scripted round"))
                    }
                    return .success(AuthoringRunner.Outcome(
                        text: LoopTests.obedientAmendment(
                            existing: existing, anchorBlockID: anchorBlockID,
                            answerID: round.answerID, title: round.answerTitle,
                            body: LoopTests.materialText(material)),
                        spoken: round.spoken, stopReason: "end_turn"))
                }
            )
            authoring.trace = { driverTraces.note($0) }

            // The comprehension ledger, over a store that lives in memory.
            let signals = SignalLedger(store: FakeSignalStore())
            let repoPath = LoopTests.repoPath
            let turnSender = TurnSender()
            let followUps = FollowUpDriver(
                registry: registry, authoring: authoring, workingIslands: workingIslands,
                record: { signal, anchor, board in
                    try signals.record(signal, anchor: anchor, boardID: board, repoPath: repoPath)
                },
                sendTurn: { question, context, islandID, blockID in
                    await turnSender.send(question, context, islandID, blockID)
                },
                trace: { driverTraces.note($0) }
            )

            // The look-up lane, with a fake runner in place of the subprocess.
            let lookups = LookupCoordinator(runner: { request, _, _, _, _, _ in
                // A click's brief is its question ("Why The race?", built from block s2's title); the round
                // is the one for that block.
                let clicked = AnchoredBrief.question(in: request.brief) == LoopTests.clickQuestion
                    ? script.forAnchor("s2") : nil
                guard let round = script.forBrief(request.brief) ?? clicked else {
                    return .failure(.launchFailed("no scripted round for \(request.brief)"))
                }
                return .success(LookupAnswer(
                    spoken: "Looked it up.",
                    detail: round.answerBody,
                    debrief: round.closes ? LoopTests.closingDebrief : nil
                ))
            })

            let dispatcher = BoardDispatcher()
            let pipeline = await PipelineTopologyTests.chain(
                transcriber: QueuedTranscriber(rounds.map(\.said)),
                sender: ScriptedSender(replies ?? rounds.map { LoopTests.lookUpBody(brief: $0.brief) }),
                selection: {
                    guard let selected = registry.islandSelection(for: boardID) else { return nil }
                    return AnchoredTurnProcessor.Selection(
                        islandID: selected.anchor.islandID, blockID: selected.anchor.block,
                        text: selected.text)
                },
                dispatcher: dispatcher,
                policy: policy,
                classifier: decides ?? PipelineTopologyTests.UnusedClassifier(),
                gateTrace: { gateTraces.note($0) },
                // Jev decides dispatch and placement.
                router: router,
                // A voice-turn island goes to the driver, as `AppModel` hands it.
                islandPresenter: { request, turns in
                    await MainActor.run {
                        _ = followUps.presentVoiceTurn(
                            boardID: boardID, question: request.question,
                            reply: request.spokenReply.isEmpty ? request.spokenGist : request.spokenReply,
                            context: VoiceTurnContext(conversation: turns, blocks: request.voiceContext),
                            anchor: request.anchorIslandID.map {
                                IslandDocument.Anchor(islandID: $0, block: request.anchorBlockID)
                            },
                            placement: request.placement)
                    }
                }
            )

            self.boardID = boardID
            self.sessionID = sessionID
            self.subjectIslandID = subjectIslandID
            self.registry = registry
            self.board = board
            self.workingIslands = workingIslands
            self.authoring = authoring
            self.followUps = followUps
            self.lookups = lookups
            self.dispatcher = dispatcher
            self.pipeline = pipeline
            self.gateTraces = gateTraces
            self.driverTraces = driverTraces
            self.requests = requests
            self.signals = signals
            self.turnSender = turnSender

            // The pipeline exists now, so the click's way into it can be closed.
            turnSender.push = { frame in await pipeline.push(frame) }

            // `AppModel`'s own callbacks, in `AppModel`'s own order.
            let runEvents = RunEventSpy(observing: lookups)
            self.runEvents = runEvents
            runEvents.onStarted = { [weak self] run in self?.workingIslands.runStarted(run) }
            runEvents.onAnswered = { [weak self] run, answer in
                guard let self else { return }
                self.workingIslands.runFinished(run, spoken: answer.spoken, failure: nil, authorFollows: true)
                let job = self.followUps.lookupAnswered(run, answer: answer)
                let decision = self.announcements.lookupAnswered(
                    run: run.id.uuidString.lowercased(), spoken: answer.spoken,
                    authoringJob: job?.id.uuidString)
                if let line = decision.line { self.spokenLines.append(line) }
            }
            let outcomes = IslandOutcomeSpy(observing: authoring)
            self.outcomes = outcomes
            outcomes.onComplete = { [weak self] job, outcome in
                guard let self else { return }
                let closed = AnswerAnnouncement.closedByAgent(
                    in: self.registry.coordinator(for: job.boardID)?
                        .document[job.islandID]?.island?.document,
                    forJob: job.id.uuidString)
                let decision = self.announcements.authoringLanded(
                    job: job.id.uuidString, spoken: outcome.spoken, closed: closed)
                if let line = decision.line { self.spokenLines.append(line) }
                self.landed.append(job)
            }

            // The dispatcher is the one seam that needs the rig back: a `ConfirmedBrief` reaching it starts a
            // look-up on the board, exactly as `AppModel.dispatchLookup` does.
            dispatcher.start = { [weak self] confirmed in
                guard let self else { return }
                self.confirmed.append(confirmed)
                // Only a look-up becomes a run.
                guard case .lookup = confirmed.kind else { return }
                _ = self.lookups.start(
                    brief: confirmed.brief, cwd: "/tmp", parentSessionID: nil,
                    scope: .board(id: self.boardID, sessionID: self.sessionID),
                    verb: .claude,
                    originIslandID: confirmed.originIslandID,
                    result: ResultDestination(amends: confirmed.subjectIslandID.map {
                        Address(surface: $0, part: confirmed.subjectBlockID) }))
            }
        }

        /// The authoring requests the model was actually given.
        var authoringRequests: [AuthoringRunner.Request] { requests.requests }

        /// The document the questions are asked of, as it stands.
        var subject: IslandDocument? {
            board.document[subjectIslandID]?.island?.document
        }

        /// Every island on the board carrying a document the authoring model wrote from scratch.
        var authoredIslands: [String] {
            board.conversationIslands()
                .filter {
                    if case .authored = $0.island?.document?.source { return true }
                    return false
                }
                .map(\.id)
        }

        /// One round, driven from its two causes: the page reporting what is highlighted, and the VAD
        /// reporting that the person stopped talking.
        func ask(_ round: Round) async {
            let host = board.host(for: subjectIslandID)
            host.handle(inbound: .selection(blockID: round.block, text: round.selectedText))

            let before = landed.count
            await pipeline.push(UserStoppedSpeakingFrame(reason: .silence))
            await waitForLanding(after: before)
        }

        /// Waits until one more answer has landed on the board. `waitUntil` takes a nonisolated closure, and
        /// everything this one has to read lives on the main actor.
        func waitForLanding(after before: Int) async {
            await waitFor { self.landed.count > before }
        }

        /// The same wait for anything else on the board or in the rig.
        func waitFor(_ condition: () -> Bool) async {
            let deadline = Date().addingTimeInterval(10)
            while Date() < deadline, !condition() {
                try? await Task.sleep(nanoseconds: 500_000)
            }
        }

        /// A `why:` click whose turn the model answers with a WORK dispatch, and the spoken answer to the
        /// question that dispatch is held for.
        func clickAndAnswerTheConfirmation(block: String) async {
            _ = await followUps.islandAction(
                boardID: boardID, islandID: subjectIslandID,
                action: IslandAction(actionType: "continue_conversation",
                                     paramsJSON: "{}", message: "why:\(block)"))
            await waitFor { self.gateTraces.lines.contains { $0.contains("open kind=") } }
            await pipeline.push(UserStoppedSpeakingFrame(reason: .silence))
            // The gate writes one line per classified reply, whichever way it went — waiting on that rather
            // than on a dispatch is what lets the declining test wait for something that happens.
            await waitFor { self.gateTraces.lines.contains { $0.contains("gate: reply ") } }
        }
    }

    /// A debrief whose agent says the thread is finished.
    static let closingDebrief = LookupDebrief(
        background: "The work card used to stay open after the answer landed.",
        goal: "Fold it away once the amendment is on the document.",
        changes: [LookupDebrief.Change(
            file: "Sources/CanvasCore/Authoring/AuthoringCoordinator.swift",
            why: "The landing is the only place that knows an answer arrived.",
            hunk: "@@\n+        foldAwayTheWork(amend, coordinator: coordinator)")],
        complete: true)

    /// Looks a scripted round up by the brief the voice model asked with, or by the block an amendment is
    /// anchored to.
    final class RoundScript: Sendable {
        private let rounds: [Round]
        init(_ rounds: [Round]) { self.rounds = rounds }
        /// The round a run's brief is for: the person's own words (the plan dispatches what was said), or the
        /// model's restatement an authoring source still carries.
        func forBrief(_ brief: String) -> Round? {
            let question = AnchoredBrief.question(in: brief)
            return rounds.first { $0.brief == brief || $0.said == question }
        }
        /// Deliberately answers nothing for a nil anchor rather than matching the unanchored round: an
        /// amendment that lost its block is a defect to surface, not a round to serve.
        func forAnchor(_ block: String?) -> Round? {
            guard let block else { return nil }
            return rounds.first { $0.block == block }
        }
        /// The round behind a non-amend authoring source, whose brief is carried differently by each case.
        func forBrief(of source: AuthoringRunner.Request.Source) -> Round? {
            switch source {
            case let .lookup(brief: brief, detail: _, facts: _, terms: _, units: _, mode: _,
                             promise: _, usualAnswer: _, followUps: _): forBrief(brief)
            case let .work(brief: brief, debrief: _, units: _, detail: _, facts: _, terms: _,
                           mode: _, promise: _, usualAnswer: _, followUps: _): forBrief(brief)
            case .followUp, .amend, .voiceTurn: nil
            }
        }
    }

    /// Every authoring request the model was given, from any thread.
    final class RequestBox: @unchecked Sendable {
        private let lock = NSLock()
        private var _requests: [AuthoringRunner.Request] = []
        var requests: [AuthoringRunner.Request] {
            lock.lock(); defer { lock.unlock() }
            return _requests
        }
        func note(_ request: AuthoringRunner.Request) {
            lock.lock(); _requests.append(request); lock.unlock()
        }
    }

    /// Every line written to a trace closure, from any thread.
    final class TraceBox: @unchecked Sendable {
        private let lock = NSLock()
        private var _lines: [String] = []
        var lines: [String] {
            lock.lock(); defer { lock.unlock() }
            return _lines
        }
        func note(_ line: String) {
            lock.lock(); _lines.append(line); lock.unlock()
        }
    }

    /// A click's way into the conversation — `VoiceModel.sendUserTurn`, which pushes the click as a
    /// `UserTurnFrame` at the head of the same pipeline a spoken turn enters, and answers whether there was a
    /// conversation to put it into.
    @MainActor
    final class TurnSender {
        var push: ((UserTurnFrame) async -> Void)?
        private(set) var sent: [(question: String, islandID: String, blockID: String?)] = []

        func send(_ question: String, _ context: String,
                  _ islandID: String, _ blockID: String?) async -> Bool {
            sent.append((question, islandID, blockID))
            guard let push else { return false }
            await push(UserTurnFrame(text: question, context: context,
                                     originIslandID: islandID, originBlockID: blockID,
                                     source: .click))
            return true
        }
    }

    /// The `ConfirmedBrief` reaching a board, which is where `AppModel` turns one into a look-up. Only the
    /// hop to the main actor is this type's own; the decision is `start`'s, and `start` is the rig's.
    final class BoardDispatcher: VoiceDispatching, @unchecked Sendable {
        var start: (@MainActor (ConfirmedBrief) -> Void)?
        func dispatch(_ confirmed: ConfirmedBrief) async throws {
            let start = self.start
            await MainActor.run { start?(confirmed) }
        }
    }

    /// A coalescer clock that never fires: narration is not what any of this is about, and a real one would
    /// schedule work past the end of a test.
    final class SilentClock: DeltaCoalescerClock, @unchecked Sendable {
        func now() async -> TimeInterval { 0 }
        func scheduleFlush(deadline: TimeInterval, action: @escaping @Sendable () async -> Void) async {}
    }

    // MARK: - The rule, three rounds deep

    /// The whole ticket in one test. The third answer's agent says the thread is finished, and the person hears so.
    @Test("three highlighted questions amend one document three times, and the third closes the thread")
    @MainActor
    func threeRoundsOnOneDocument() async throws {
        let rig = await Rig(rounds: Self.rounds)

        for round in Self.rounds {
            await rig.ask(round)
        }

        // The anchor reached the gate on every round — the one claim the whole ticket rests on, read off the
        // gate's own trace rather than off any value this test holds.
        for round in Self.rounds {
            #expect(rig.gateTraces.lines.contains {
                $0.contains("anchor: island=answer-1 block=\(round.block!) answered=lookup")
            }, "round anchored on \(round.block!) never reached the gate, got \(rig.gateTraces.lines)")
        }

        // One island, still.
        #expect(rig.authoredIslands == ["answer-1"],
                "an anchored answer is written INTO its subject, got \(rig.authoredIslands)")

        let document = try #require(rig.subject, "the subject island is gone")
        #expect(document.amendments.count == 3, "got \(document.amendments.count)")
        #expect(document.amendments.map(\.anchorBlockID) == ["s2", "s4", "s6"],
                "each amendment names the block it was anchored to, got \(document.amendments.map(\.anchorBlockID))")
        // The run's brief is the person's words.
        #expect(document.amendments.map(\.question) == Self.rounds.map(\.said))

        // Every revision is the one the amendment's own write produced, and they are consecutive: three
        // landings, three revisions.
        let revisions = document.amendments.map(\.revision)
        #expect(revisions == [revisions[0], revisions[0] + 1, revisions[0] + 2],
                "an amendment records the revision it produced, got \(revisions)")

        // All three answers are in the document, each one reading immediately after the block it answers.
        let row = try #require(document.text.components(separatedBy: "\n").first)
        #expect(row == "root = Card([h, s2, a1, s4, a2, s6, a3])",
                "the answers read after the blocks they were asked about, got \(row)")
        // Each answer's prose is what the LOOK-UP returned, carried through the material `FollowUpDriver`
        // built from it — `Answer.detail` for the two research rounds, the debrief's goal for the change
        // round.
        for round in Self.rounds {
            let expected = round.closes ? Self.closingDebrief.goal : round.answerBody
            #expect(document.text.contains("\(round.answerID)Body = Prose(\"\(expected)\")"),
                    "round \(round.answerID)'s answer did not come from what the look-up returned")
        }
        // And nothing was lost on the way: every block that was there before the first question is still
        // there after the third.
        for block in ["h", "s2", "s2body", "s4", "s4body", "s6", "s6body"] {
            #expect(document.text.contains("\n\(block) = ") || document.text.hasPrefix("\(block) = "),
                    "\(block) was dropped by an amendment")
        }

        // Each round's work card is minimized, on the arrow it was drawn with — folded away, never merged
        // into the answer.
        let working = rig.board.conversationIslands().filter { $0.id.hasPrefix("working-") }
        #expect(working.count == 3, "one work card per question, got \(working.count)")
        #expect(working.allSatisfy { $0.island?.minimized == true },
                "a work card stays open when its answer never landed")

        // The agent closed the thread on round three, and only round three.
        #expect(document.amendments.map(\.closedByAgent) == [false, false, true],
                "got \(document.amendments.map(\.closedByAgent))")
        #expect(rig.spokenLines.count == 3, "one spoken line per answer, got \(rig.spokenLines)")
        #expect(rig.spokenLines.last == "The fold is the last piece. I think that's the whole picture.",
                "the closing sentence rides on the answer's own line, got \(String(describing: rig.spokenLines.last))")
        #expect(!rig.spokenLines.dropLast().contains { $0.contains(AnswerAnnouncement.wholePicture) },
                "only the round the agent closed says so, got \(rig.spokenLines)")

        #expect(rig.driverTraces.lines.filter { $0.hasPrefix("authoring amend subject=answer-1") }.count == 3,
                "got \(rig.driverTraces.lines.filter { $0.contains("authoring amend") })")

        // And each question was RECORDED, at the block it was asked at. The shape has to be the `why:`
        // click's exactly — same case, same anchor kind, same payload field — because the query that reads
        // them back cannot tell a spoken question from a clicked one and must not have to.
        let recorded = try rig.signals.signals(case: .askedAbout, boardID: rig.boardID)
        #expect(recorded.count == 3, "one signal per anchored round, got \(recorded.count)")
        #expect(recorded.map(\.anchor) == [
            .block(islandID: "answer-1", blockID: "s6"),
            .block(islandID: "answer-1", blockID: "s4"),
            .block(islandID: "answer-1", blockID: "s2"),
        ], "newest first, each naming the block it was asked at — got \(recorded.map(\.anchor))")
        #expect(recorded.compactMap(Self.question(of:)) == Self.rounds.map(\.said).reversed(),
                "each signal carries the question that was asked, got \(recorded.map(\.outcome))")
        #expect(rig.driverTraces.lines.filter { $0.hasPrefix("signal recorded askedAbout") }.count == 3,
                "got \(rig.driverTraces.lines.filter { $0.contains("signal") })")

        // Once per run, and the same guard the authoring does it under: a terminal callback re-delivered —
        // which happens for real, when `closeOrphans` re-closes runs at launch — must not put one question
        // into the next reader's prompt twice.
        let lastRun = try #require(rig.lookups.runs.last)
        guard case let .answered(answer) = lastRun.state else {
            Issue.record("the last run did not answer, got \(lastRun.state)")
            return
        }
        #expect(rig.followUps.lookupAnswered(lastRun, answer: answer) == nil,
                "a re-delivered answer authors nothing")
        #expect(try rig.signals.signals(case: .askedAbout, boardID: rig.boardID).count == 3,
                "a re-delivered answer recorded its question a second time")

        // The model was asked to AMEND every time, and was shown the document as it stood — which is how
        // round two can be built on round one's answer rather than on the document as it was minted.
        #expect(rig.authoringRequests.count == 3)
        guard case let .amend(existingAtRoundThree, _, _, material) = rig.authoringRequests[2].source else {
            Issue.record("round three was not an amendment, got \(rig.authoringRequests[2].source)")
            return
        }
        #expect(existingAtRoundThree.contains("a1Body"), "round three was shown round one's answer")
        #expect(existingAtRoundThree.contains("a2Body"), "round three was shown round two's answer")
        guard case .work = material else {
            Issue.record("a debrief routes the answer to the work spine, got \(material)")
            return
        }
    }

    // MARK: - The negative

    /// The other half of the rule. A question asked with nothing highlighted is not about anything on the
    /// board, so its answer must not be written into a document nobody pointed at.
    @Test("a fourth question asked with nothing selected lands on its own card")
    @MainActor
    func afterThreeRoundsAnUnanchoredQuestionMintsItsOwnIsland() async throws {
        let rig = await Rig(rounds: Self.rounds + [Self.fourth])

        for round in Self.rounds {
            await rig.ask(round)
        }
        let textAfterThree = try #require(rig.subject?.text)

        await rig.ask(Self.fourth)

        let document = try #require(rig.subject)
        #expect(document.amendments.count == 3,
                "an unanchored question amended nothing, got \(document.amendments.count)")
        #expect(document.text == textAfterThree,
                "the subject document was rewritten by a question that was not about it")

        // The fourth answer is on a card of its own — the working island the look-up already had, which is
        // where an unanchored answer goes.
        let fourthIsland = try #require(rig.landed.last?.islandID)
        #expect(fourthIsland != rig.subjectIslandID)
        let answer = try #require(rig.board.document[fourthIsland]?.island?.document)
        #expect(answer.text.contains("Six configs moved into the database."),
                "the fourth answer is not on its own card either")
        #expect(answer.amendments.isEmpty, "a minted answer is not an amendment")
        #expect(rig.board.conversationIslands().count == 5,
                "the subject plus one card per question, got \(rig.board.conversationIslands().map(\.id))")

        // And the gate was told there was nothing to anchor to.
        #expect(!rig.gateTraces.lines.contains { $0.contains("anchor: island=answer-1 block=none") })
        #expect(rig.gateTraces.lines.filter { $0.contains("anchor: island=") }.count == 3,
                "three anchored turns, one unanchored, got \(rig.gateTraces.lines)")

        // And it recorded nothing, which is what it recorded before this ticket and what it must go on
        // recording: a question asked with nothing highlighted names no block, and a signal anchored on a
        // block nobody pointed at would put a question into the next reader's prompt at a paragraph it was
        // never about.
        let recorded = try rig.signals.signals(case: .askedAbout, boardID: rig.boardID)
        #expect(recorded.count == 3,
                "the unanchored round wrote a signal, got \(recorded.map(\.anchor))")
        let everything = try rig.signals.signals(anchor: .document(islandID: rig.subjectIslandID),
                                                 boardID: rig.boardID)
        #expect(everything.isEmpty,
                "an unanchored question is not a question about the subject document either, got \(everything)")
    }

    // MARK: - The loop closing on the next reader

    /// The compounding, end to end, and the whole reason the signal above is worth writing.
    @Test("the questions this reader asked by speaking reach the next reader's prompt")
    @MainActor
    func spokenQuestionsCompoundForTheNextReader() async throws {
        let rig = await Rig(rounds: Self.rounds)
        for round in Self.rounds {
            await rig.ask(round)
        }

        // The query Task 13 wrote, made the way `AuthoringCoordinator` makes it: by repository and by the
        // subject a brief names, never by board.
        let prior = try rig.signals.priorQuestions(repoPath: Self.repoPath, subject: "PR 22")
        #expect(prior.map(\.blockID) == ["s6", "s4", "s2"],
                "newest first, one per block — got \(prior.map(\.blockID))")
        #expect(prior.map(\.question) == Self.rounds.map(\.said).reversed(),
                "the next reader is shown what was actually asked, got \(prior.map(\.question))")

        // Scoped to the subject, not to the repository's last three questions: a reader of a different change
        // is asked about their own.
        #expect(try rig.signals.priorQuestions(repoPath: Self.repoPath, subject: "PR 99").isEmpty)
        #expect(try rig.signals.priorQuestions(repoPath: Self.repoPath, subject: nil).isEmpty)
    }

    // MARK: - One question, one row

    /// What a `why:` click's question is, given the subject document: the router builds it from the section's
    /// own title.
    static let clickQuestion = "Why The race?"

    /// The invariant the two writers have to agree on, driven through the whole chain because that is the
    /// only place it is visible.
    @Test("a why: click that the model answers with a look-up records the question once, not twice")
    @MainActor
    func aClickThatBecomesALookUpRecordsItsQuestionOnce() async throws {
        let round = Self.rounds[0]
        let rig = await Rig(rounds: [round])

        let before = rig.landed.count
        let job = await rig.followUps.islandAction(
            boardID: rig.boardID, islandID: rig.subjectIslandID,
            action: IslandAction(actionType: "continue_conversation",
                                 paramsJSON: "{}", message: "why:\(round.block!)"))
        #expect(job == nil, "the conversation took the turn; the driver authors nothing itself")
        #expect(rig.turnSender.sent.count == 1, "the click never became a turn")
        await rig.waitForLanding(after: before)

        // The chain really ran: the click's turn produced a look-up whose answer was amended into the
        // document it was clicked on.
        let document = try #require(rig.subject)
        #expect(document.amendments.map(\.anchorBlockID) == [round.block],
                "got \(document.amendments.map(\.anchorBlockID))")

        // And exactly one row for the one question.
        let recorded = try rig.signals.signals(case: .askedAbout, boardID: rig.boardID)
        #expect(recorded.count == 1,
                "one question, one row — got \(recorded.map { ($0.anchor, Self.question(of: $0)) })")
        #expect(recorded.first?.anchor == .block(islandID: "answer-1", blockID: round.block!))
        // The row that survives is what the person asked, not the model's restatement of it.
        #expect(recorded.first.flatMap(Self.question(of:)) == Self.clickQuestion,
                "got \(recorded.compactMap(Self.question(of:)))")
        #expect(rig.driverTraces.lines.filter { $0.hasPrefix("signal recorded") }.count == 1,
                "got \(rig.driverTraces.lines.filter { $0.contains("signal") })")

        // And the next reader gets it once, not twice.
        let prior = try rig.signals.priorQuestions(repoPath: Self.repoPath, subject: "race")
        #expect(prior.map(\.question) == [Self.clickQuestion], "got \(prior)")
    }

    /// The case the first suppression got wrong, and the reason this round exists.
    @Test("a why: click the model escalates into work still records its question")
    @MainActor
    func aClickThatBecomesWorkRecordsItsQuestion() async throws {
        let rig = await Rig(
            rounds: [Self.answeredAloud],
            replies: [Self.dispatchBody(brief: "fix the amendment race in PR 22")],
            decides: ScriptedClassifier(.confirm),
            policy: .confirmEverything)

        await rig.clickAndAnswerTheConfirmation(block: "s2")

        // The work really went, after the person said yes.
        let confirmed = try #require(rig.confirmed.first,
                                     "no brief reached the dispatcher — \(rig.gateTraces.lines)")
        #expect(confirmed.kind == .lookup(.claude), "got \(confirmed.kind)")

        let recorded = try rig.signals.signals(case: .askedAbout, boardID: rig.boardID)
        #expect(recorded.count == 1,
                "the question the model acted on is the one most worth keeping — got \(recorded.count)")
        #expect(recorded.first?.anchor == .block(islandID: "answer-1", blockID: "s2"))
        #expect(recorded.first.flatMap(Self.question(of:)) == Self.clickQuestion,
                "got \(recorded.compactMap(Self.question(of:)))")
    }

    /// The other half of the same hole: a dispatch the person DECLINES.
    @Test("a why: click whose dispatch the person declines still records its question")
    @MainActor
    func aClickWhoseDispatchIsDeclinedRecordsItsQuestion() async throws {
        let rig = await Rig(
            rounds: [Self.answeredAloud],
            replies: [Self.dispatchBody(brief: "fix the amendment race in PR 22")],
            decides: ScriptedClassifier(.cancel),
            policy: .confirmEverything)

        await rig.clickAndAnswerTheConfirmation(block: "s2")

        #expect(rig.confirmed.isEmpty,
                "a declined dispatch reaches no dispatcher — \(rig.gateTraces.lines)")
        #expect(rig.lookups.runs.isEmpty)

        let recorded = try rig.signals.signals(case: .askedAbout, boardID: rig.boardID)
        #expect(recorded.count == 1,
                "declining the work does not unask the question — got \(recorded.count)")
        #expect(recorded.first?.anchor == .block(islandID: "answer-1", blockID: "s2"))
        #expect(recorded.first.flatMap(Self.question(of:)) == Self.clickQuestion,
                "got \(recorded.compactMap(Self.question(of:)))")
    }

    /// And the mechanism is inert when there is no click at all: a question asked by highlighting and
    /// speaking records its own row, from `lookupAnswered`, with nothing remembered to suppress it.
    @Test("a spoken anchored question with no click behind it records its one row")
    @MainActor
    func aSpokenQuestionWithNoClickRecordsItsOwnRow() async throws {
        let round = Self.rounds[0]
        let rig = await Rig(rounds: [round])

        await rig.ask(round)

        #expect(rig.turnSender.sent.isEmpty, "nothing was clicked")
        let recorded = try rig.signals.signals(case: .askedAbout, boardID: rig.boardID)
        #expect(recorded.count == 1, "got \(recorded.count)")
        #expect(recorded.first?.anchor == .block(islandID: "answer-1", blockID: round.block!))
        // A spoken question has no click text to keep, so the run's brief, the person's words, is the question.
        #expect(recorded.first.flatMap(Self.question(of:)) == round.said,
                "got \(recorded.compactMap(Self.question(of:)))")
    }

    // MARK: - One bucket per island

    /// Three questions about one document are ONE bucket. What is under test is the ANCHOR the rows carry,
    /// which is the same whichever writer puts them there: a later reader's query cannot tell a spoken
    /// question from a clicked one, and must not have to.
    @Test("three questions about one island come back as one bucket, not three unrelated anchors")
    @MainActor
    func questionsAboutOneIslandAreOneBucket() async throws {
        let rig = await Rig(rounds: Self.rounds)
        let store = FakeSignalStore()
        let ledger = SignalLedger(store: store)
        let boardID = rig.boardID
        let turns = TurnBox()
        let driver = FollowUpDriver(
            registry: rig.registry, authoring: rig.authoring,
            record: { signal, anchor, board in try ledger.record(signal, anchor: anchor, boardID: board) },
            sendTurn: { question, _, islandID, blockID in
                turns.note(question, islandID, blockID)
                return false
            },
            trace: { _ in }
        )

        for block in ["s2", "s4", "s6"] {
            _ = await driver.islandAction(
                boardID: boardID, islandID: rig.subjectIslandID,
                action: IslandAction(actionType: "continue_conversation",
                                     paramsJSON: "{}", message: "why:\(block)"))
        }

        let recorded = try ledger.signals(case: .askedAbout, boardID: boardID)
        #expect(recorded.count == 3, "got \(recorded.count)")
        // Newest first, which is every query on this ledger's promise.
        #expect(recorded.map(\.anchor) == [
            .block(islandID: "answer-1", blockID: "s6"),
            .block(islandID: "answer-1", blockID: "s4"),
            .block(islandID: "answer-1", blockID: "s2"),
        ], "three questions about one island, got \(recorded.map(\.anchor))")
        #expect(recorded.allSatisfy { signal in
            if case .block(islandID: "answer-1", _) = signal.anchor { return true }
            return false
        }, "one bucket, keyed by the island — got \(recorded.map(\.anchor))")

        // And each click was OFFERED to the conversation carrying the island and the block it was asked at,
        // which is what would put the answer back into this same document rather than onto a card of its own.
        #expect(turns.blocks == ["s2", "s4", "s6"], "got \(turns.blocks)")
        #expect(turns.islands == ["answer-1", "answer-1", "answer-1"], "got \(turns.islands)")
        #expect(turns.questions.allSatisfy { $0.hasPrefix("Why ") }, "got \(turns.questions)")
    }

    /// A purely in-memory `SignalEventStore`, the same shape `SignalQueryTests` uses.
    final class FakeSignalStore: SignalEventStore, @unchecked Sendable {
        private let lock = NSLock()
        private var rows: [JournalEvent] = []
        private var nextID: Int64 = 1

        @discardableResult
        func append(_ event: JournalEvent) throws -> JournalEvent {
            lock.lock(); defer { lock.unlock() }
            var recorded = event
            recorded.id = nextID
            nextID += 1
            rows.append(recorded)
            return recorded
        }

        func events(boardID: UUID) throws -> [JournalEvent] {
            lock.lock(); defer { lock.unlock() }
            return rows.filter { $0.boardID == boardID }
        }

        func signals(anchorKind: String, repoPath: String, limit: Int) throws -> [JournalEvent] {
            lock.lock(); defer { lock.unlock() }
            return Array(rows.reversed().filter { event in
                guard case let .comprehensionSignal(kind, _, _, _, path) = event.kind else { return false }
                return kind == anchorKind && path == repoPath
            }.prefix(limit))
        }
    }

    /// The turns a click produced, in order.
    @MainActor
    final class TurnBox {
        private(set) var blocks: [String?] = []
        private(set) var islands: [String] = []
        private(set) var questions: [String] = []
        func note(_ question: String, _ islandID: String, _ blockID: String?) {
            questions.append(question)
            islands.append(islandID)
            blocks.append(blockID)
        }
    }

    // MARK: -: a highlighted question is a question

    /// Jev reads a highlighted question as one to answer, not work.
    struct QuestionRouter: VoiceTurnRouting {
        func jevAnswers(_ moment: JevCallMoment, _ input: VoiceTurnRoutingInput) async throws -> JevAnswers? {
            moment == .final ? JevAnswers(requestIntelligible: 0.95, turnKind: .init(.respond, confidence: 0.9),
                                          needsWork: 0.1, answerSize: .init(score: 3, confidence: 0.9)) : nil
        }
    }

    @Test("a highlighted question Jev reads as a question amends its block in place and records one row")
    @MainActor
    func aHighlightedQuestionAmendsInPlace() async throws {
        let round = Self.rounds[0]
        let rig = await Rig(rounds: [round], replies: [Self.answerBody], router: QuestionRouter())

        await rig.ask(round)

        #expect(rig.lookups.runs.isEmpty, "a question is answered, not sent to an agent")
        let document = try #require(rig.subject)
        #expect(document.amendments.map(\.anchorBlockID) == [round.block],
                "got \(document.amendments.map(\.anchorBlockID))")
        let recorded = try rig.signals.signals(case: .askedAbout, boardID: rig.boardID)
        #expect(recorded.count == 1, "got \(recorded.count)")
        #expect(recorded.first?.anchor == .block(islandID: "answer-1", blockID: round.block!))
        #expect(recorded.first.flatMap(Self.question(of:)) == round.said)
        // The row carries the island it was asked on, so the next reader of PR 22 is met with it though the
        // question only says "that race".
        let prior = try rig.signals.priorQuestions(repoPath: Self.repoPath, subject: "PR 22")
        #expect(prior.map(\.question) == [round.said])
    }

    /// The voice model's answer to a question: words, no tool.
    static let answerBody = """
    event: content_block_start
    data: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}

    event: content_block_delta
    data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Only when a second question beats the first answer."}}

    event: content_block_stop
    data: {"type":"content_block_stop","index":0}

    event: message_stop
    data: {"type":"message_stop"}

    """
}
