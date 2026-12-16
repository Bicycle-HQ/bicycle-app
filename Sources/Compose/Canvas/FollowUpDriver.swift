import Base
import Foundation
import KnowledgeBase
import RuntimeCore
import Whiteboard
import VoiceTurn

// Clicks are turns for the voice model; with no live conversation they go to the board's text-only pipeline, and only when that is unavailable is a document authored here.
@MainActor
public final class FollowUpDriver {

    let registry: any BoardSurfaces
    let authoring: AuthoringCoordinator
    /// The working island each answered look-up is merged into.
    private let workingIslands: WorkingIslandDriver?
    /// A closure because `CanvasCore` cannot name `Journal` (JournalKit links SQLite). Throws so a failed write is reported.
    private let record: (ComprehensionSignal, Anchor, UUID) throws -> Void
    /// Puts a click into the live conversation as a user turn: `(question, context, islandID, blockID)`.
    /// Returns false when there is no conversation; `islandAction` then answers the click another way.
    private let sendTurn: @MainActor (String, String, String, String?) async -> Bool
    /// With no live conversation, puts the click to the board's text-only pipeline: `(question, context, islandID, blockID, boardID)`; false when that lane is unavailable.
    private let sendTypedTurn: (@MainActor (String, String, String, String?, UUID) async -> Bool)?
    let trace: @Sendable (String) -> Void
    let focusIsland: @MainActor (UUID, String) -> Void
    /// Asks Jev whether a video would help an answer whose report named no medium. nil leaves it to `LocalMediaJudge`.
    private let askJev: JevMediaDecision.Ask?
    private var mediaTasks: [UUID: Task<Void, Never>] = [:]

    /// Runs handed to authoring in this launch, so a re-delivered callback is not authored twice. Delivery itself is
    /// `WorkRun.delivered`, set when the island lands.
    var authoredRuns: Set<UUID> = []
    /// The deep runs writing fields into the board's
    /// skill island while they work, by run id.
    var deepRuns: [UUID: DeepRun] = [:]
    var storedAnswerSections: [String: String] = [:]
    /// Deep runs resumed with queued questions, by task.
    var deepFollowUps: [UUID: DeepFollowUp] = [:]
    public var resumeDeepRun: (@MainActor (_ run: WorkRun, _ message: String) -> UUID?)?
    public var quickSourceText: (@MainActor (_ source: String, _ boardID: UUID) -> String?)?
    public var quickSourceFigure: (@MainActor (_ boardID: UUID) -> VoiceImage?)?
    public var playingLoop: (@MainActor (_ boardID: UUID) -> (islandID: String, statementID: String)?)?
    public var announceMilestone: (@MainActor (_ boardID: UUID, _ context: String) -> Void)?
    public var revealSection: (@MainActor (_ boardID: UUID, _ islandID: String, _ anchor: String) -> Void)?
    /// Draws operations on a board's sketch and shows it. `walk` is the walk over a drawn map, empty otherwise.
    public var drawSketch: (@MainActor (_ boardID: UUID, _ operations: [DrawOperation],
                                        _ walk: [SketchFieldDrawer.WalkStep]) -> Void)?
    /// Sketch ids drawn from a pack's sketch field, by board, so a redraw deletes what the map no longer has.
    var sketchDrawn: [UUID: Set<String>] = [:]
    /// Milestones already told, as `<subject>|<field>`.
    var toldMilestones: Set<String> = []

    /// The view moves to the island at first content only when the turn's record says so (`TurnRecord.movesView`).
    func firstContentFocus(_ record: TurnRecord?) -> @MainActor (AuthoringCoordinator.Job) -> Void {
        let focus = focusIsland
        return { job in
            if TurnRecord.movesView(record, to: job.islandID) { focus(job.boardID, job.islandID) }
        }
    }

    /// Clear Board: forgets this board's deep runs, drawn sketch ids, shown answers and told milestones. Returns how many entries went.
    @discardableResult
    public func forget(boardID: UUID, islands: Set<String>, subjects: Set<String>) -> Int {
        var subjects = subjects
        let runs = deepRuns.filter { $0.value.boardID == boardID }
        for run in runs.values { subjects.formUnion([run.subject, run.twoWay].compactMap { $0 }) }
        deepRuns = deepRuns.filter { $0.value.boardID != boardID }
        let followUps = deepFollowUps.filter { $0.value.subject.board == boardID }.count
        deepFollowUps = deepFollowUps.filter { $0.value.subject.board != boardID }
        let sketch = sketchDrawn.removeValue(forKey: boardID)?.count ?? 0
        let answers = storedAnswerSections.count
        storedAnswerSections = storedAnswerSections.filter { key, _ in
            !islands.contains { key.hasPrefix($0 + "\n") }
        }
        let told = toldMilestones.count
        toldMilestones = toldMilestones.filter { key in !subjects.contains { key.hasPrefix($0 + "|") } }
        return runs.count + followUps + sketch + (answers - storedAnswerSections.count)
            + (told - toldMilestones.count)
    }
    /// The one owner of "is this board busy".
    public lazy var boardBusy = BoardBusy(trace: trace)
    /// Says one short line in the voice about a board. Set by the app.
    public var sayLine: (@MainActor (_ boardID: UUID, _ line: String) -> Void)?
    /// Posts one notice about a board with a "Go to island" action, whose
    /// press calls `go`. Set by the app.
    public var postIslandNotice: (@MainActor (_ boardID: UUID, _ text: String,
                                              _ go: @escaping @MainActor () -> Void) -> Void)?
    var deepReadTold: Set<String> = []

    private struct ClickedAnchor: Hashable {
        let islandID: String
        let blockID: String
    }

    /// Questions a click recorded and then handed to the conversation, so a run naming the same anchor does not record a second row. Consumed on first match.
    private var questionsHandedToTheConversation: [ClickedAnchor: (question: String, at: Date)] = [:]

    /// How long a click's handed-over question can still be the one a run or voice-turn answer is for.
    static let clickTurnWindow: TimeInterval = 60

    /// Takes the click's entry for this anchor if it is the one `at` is for:
    /// handed over before `at`, within the window. A stale entry is dropped.
    private func takeClickedQuestion(_ anchor: ClickedAnchor, at: Date) -> String? {
        guard let entry = questionsHandedToTheConversation.removeValue(forKey: anchor) else { return nil }
        let age = at.timeIntervalSince(entry.at)
        guard age >= -1, age <= Self.clickTurnWindow else {
            trace("click entry dropped: its turn is over — \(entry.question.prefix(60))")
            return nil
        }
        return entry.question
    }

    private func recordAsked(_ question: String, islandID: String, blockID: String, boardID: UUID) {
        let about = registry.surface(for: boardID)?.document[islandID]?.label
        let signal = ComprehensionSignal.askedAbout(location: SignalLedger.askedLocation(question: question, about: about))
        do {
            try record(signal, .block(islandID: islandID, blockID: blockID), boardID)
            trace("signal recorded \(Self.describe(signal))")
        } catch {
            trace("signal NOT recorded: \(error.localizedDescription)")
        }
    }

    public init(
        registry: any BoardSurfaces,
        authoring: AuthoringCoordinator,
        workingIslands: WorkingIslandDriver? = nil,
        record: @escaping (ComprehensionSignal, Anchor, UUID) throws -> Void = { _, _, _ in },
        sendTurn: @escaping @MainActor (String, String, String, String?) async -> Bool = { _, _, _, _ in false },
        sendTypedTurn: (@MainActor (String, String, String, String?, UUID) async -> Bool)? = nil,
        askJev: JevMediaDecision.Ask? = nil,
        trace: @escaping @Sendable (String) -> Void = { Trace.line($0) },
        focusIsland: @escaping @MainActor (UUID, String) -> Void = { _, _ in }
    ) {
        self.askJev = askJev
        self.registry = registry
        self.authoring = authoring
        self.workingIslands = workingIslands
        self.record = record
        self.sendTurn = sendTurn
        self.sendTypedTurn = sendTypedTurn
        self.trace = trace
        self.focusIsland = focusIsland
    }

    /// Writes a work run's outcome onto the plan the brief carried, through the same path as the model's `draw`. A `.stale` is left: the person is drawing.
    private func reportOntoThePlan(boardID: UUID, brief: String, debrief: LookupDebrief) {
        guard PlanOutcome.cameFromADrawnPlan(brief: brief) else { return }
        guard let coordinator = registry.surface(for: boardID) else { return }
        let plan = DrawnPlan(document: coordinator.document)
        guard !plan.isEmpty else { return }
        let operations = PlanOutcome.annotations(plan: plan, debrief: debrief)
        guard !operations.isEmpty else {
            trace("plan outcome: \(plan.nodes.count) node(s) on the board, none the report names")
            return
        }
        let planned = DrawPlanner.plan(operations, in: coordinator.document, layout: LayeredLayout())
        guard !planned.writes.isEmpty else { return }
        _ = coordinator.applyModelWriteBatch(planned.writes, focus: nil)
        trace("plan outcome: annotated \(operations.count) of \(plan.nodes.count) node(s)")
    }

    // MARK: - A look-up came back

    @discardableResult
    public func lookupAnswered(_ run: WorkRun, answer: LookupAnswer) -> AuthoringCoordinator.Job? {
        guard case let .board(boardID, _) = run.scope else {
            trace("authoring skipped — run \(run.id.uuidString.lowercased()) has no board")
            return nil
        }
        guard !ChatReplayBoards.shared.isScriptJob(run.id) else {
            trace("authoring skipped — run \(run.id.uuidString.lowercased()) is the tour's chat replay script job")
            return nil
        }
        // Backstop: the result owner delivers only to an open board.
        guard registry.surface(for: boardID) != nil else {
            trace("authoring refused run=\(run.id.uuidString.lowercased()) — board"
                  + " \(boardID.uuidString.prefix(8)) is not open")
            return nil
        }
        // A streamed field wins over the final report's.
        let answer = withStreamedFields(run, answer: answer)
        // A field rewrite of this run is being written; the whole plan lands after it.
        if let inFlight = deferFinalLanding(run, answer: answer) { return inFlight }
        if let subject = run.presentation?.twoWay, let landed = twoWayRunAnswered(run, answer: answer, subject: subject) {
            return landed
        }
        guard authoredRuns.insert(run.id).inserted else {
            trace("authoring skipped — run \(run.id.uuidString.lowercased()) is already authored")
            return nil
        }
        // A run with no Jev answers writes from the facts and mandatory lines alone.
        var instructions = AuthorInstructions(presentation: run.presentation)
        trace("[canvas island-plan] agent island purposes run=\(run.id.uuidString.lowercased())"
              + " carried=\(run.presentation == nil ? "no" : "yes")"
              + " picture=\(run.presentation?.picture.map { "(" + $0.traceText + ")" } ?? "none")")
        let skillPlan = Self.presentationPlan(for: answer).map { plan -> PresentationPlan in
            guard let diff = PullRequestMaterialStore.shared.entry(board: boardID)?.diff, !diff.isEmpty else { return plan }
            let filled = plan.resolvingHunks(diff: diff)
            if filled.refs > 0 { trace("presentation-skills: plan hunks resolved=\(filled.resolved)/\(filled.refs)") }
            return filled.plan
        }
        instructions.plan = skillPlan
        // A skill subject's deep run never writes into the live explanation island.
        if let pending = deepFollowUps.removeValue(forKey: run.taskID) {
            return deepFollowUpAnswered(run, answer: answer, pending: pending)
        }
        if let skillPlan, !skillPlan.skill.isGeneral,
           let subject = PresentationSkillRegistry.shared.deepRunSubject(run.id) {
            return deepRunEnded(run, answer: answer, plan: skillPlan, subject: subject)
        }
        if let skillPlan {
            PresentationSkillRegistry.shared.setBoardContext(skillPlan.skill, plan: skillPlan, board: boardID)
            if let field = skillPlan.skill.sketchField, let value = Self.planValue(field, json: skillPlan.json),
               drawSketchField(field, value: value, skill: skillPlan.skill, boardID: boardID) {
                trace("sketch field drawn name=\(field) skill=\(skillPlan.skill.tag) path=agent island")
            }
            instructions.changeMapIsland = Self.changeMapIsland(PullRequestMaterialStore.shared.entry(board: boardID),
                                                                on: registry.surface(for: boardID))
        }
        let amends = run.result.amends
        trace("presentation-skills: answer run=\(run.id.uuidString.lowercased().prefix(8))"
              + " skill=\(skillPlan?.skill.tag ?? answer.planSkill ?? PresentationSkill.generalID + "@1")"
              + " plan=\(skillPlan == nil ? "none" : "yes") missing=\(answer.planMissing.joined(separator: ","))")

        // The answer decides the route: a filled `debrief` means the subject is a change, explained in teaching order; else research.
        let material: AuthoringRunner.Request.Material
        if let debrief = answer.debrief {
            trace(
                "authoring as work — \(debrief.changes.count) changes, "
                    + "\(answer.units.count) units, "
                    + "figure \(debrief.figure == nil ? "none" : "yes")"
            )
            material = .work(debrief: debrief, units: answer.units,
                             detail: answer.detail, facts: answer.facts, terms: answer.terms,
                             mode: answer.mode.rawValue, promise: answer.promise,
                             usualAnswer: answer.usualAnswer, followUps: answer.followUps)
            // The report goes back onto the drawing it came from, before authoring.
            reportOntoThePlan(boardID: boardID, brief: run.brief, debrief: debrief)
        } else {
            material = .lookup(detail: answer.detail, facts: answer.facts, terms: answer.terms,
                               units: answer.units, mode: answer.mode.rawValue,
                               promise: answer.promise, usualAnswer: answer.usualAnswer,
                               followUps: answer.followUps)
        }

        // Record the question at its block before placement; once per run; a failed write is traced only. Skipped for a click's own question (see `questionsHandedToTheConversation`).
        let question = AnchoredBrief.question(in: run.brief)
        if let amends, let blockID = amends.part {
            let clicked = ClickedAnchor(islandID: amends.surface, blockID: blockID)
            if let clickedQuestion = takeClickedQuestion(clicked, at: run.startedAt) {
                trace("signal already recorded by the click — \(clickedQuestion.prefix(60))")
            } else {
                recordAsked(question, islandID: amends.surface, blockID: blockID, boardID: boardID)
            }
        }

        // Anchored means amend when the subject island takes an answer; otherwise a new island.
        if let subjectIslandID = amends?.surface,
           let coordinator = registry.surface(for: boardID),
           let subject = coordinator.document[subjectIslandID]?.island?.document,
           subject.takesAnswer {
            trace(
                "authoring amend subject=\(subjectIslandID)"
                    + " block=\(amends?.part ?? "none")"
                    + " run=\(run.id.uuidString.lowercased())"
            )
            // The handover is a baton for one authoring job; take it so the folded timeline does not live on.
            _ = workingIslands?.takeHandover(for: run.id)
            // The working card stays its own card; `AuthoringCoordinator` folds it when the amendment lands.
            let amendContext = AuthoringCoordinator.AmendContext(
                runID: run.id,
                workingIslandID: workingIslands.map { _ in WorkingIslandDriver.islandID(for: run) }
            )
            let amending = authoring.author(
                boardID: boardID,
                source: .amend(
                    existingDocument: subject.text, question: question,
                    anchorBlockID: amends?.part, material: material
                ),
                title: question,
                parentIslandID: nil,
                anchor: nil,
                into: subjectIslandID,
                amendContext: amendContext,
                reader: run.reader,
                form: run.form, said: run.said,
                records: answer.records, images: answer.images, instructions: instructions
            )
            return amending
        }

        let source: AuthoringRunner.Request.Source
        switch material {
        case let .work(debrief, units, detail, facts, terms, mode, promise, usualAnswer, followUps):
            source = .work(brief: run.brief, debrief: debrief, units: units,
                           detail: detail, facts: facts, terms: terms,
                           mode: mode, promise: promise, usualAnswer: usualAnswer,
                           followUps: followUps)
        case let .lookup(detail, facts, terms, units, mode, promise, usualAnswer, followUps):
            source = .lookup(brief: run.brief, detail: detail, facts: facts, terms: terms,
                             units: units, mode: mode, promise: promise,
                             usualAnswer: usualAnswer, followUps: followUps)
        case let .voiceTurn(outline, context):
            source = .voiceTurn(question: run.brief, outline: outline, context: context)
        }

        // A missing unattended renderer keeps the decision in the trace but reserves no placeholder. An answer that named no medium is authored at once while Jev is asked in parallel.
        let rendererAvailable = authoring.videoRenderingAvailable
        let local = LocalMediaJudge.judge(brief: run.brief, answer: answer)
        let candidates = answer.media == nil ? JevMediaDecision.candidates(in: answer.units) : []
        let jev = (rendererAvailable && !candidates.isEmpty) ? askJev : nil
        let video: VideoBrief?
        if jev != nil {
            video = nil
            trace("media source=jev decision=pending renderer=yes candidates=\(candidates.count)")
        } else {
            let media = local
            video = rendererAvailable ? media.video : nil
            trace(
                "media source=\(media.source.rawValue) decision=\(media.decision.rawValue)"
                    + " renderer=\(rendererAvailable ? "yes" : "no")"
                    + " time=\(media.scores.timeOrMagnitude) perspective=\(media.scores.perspective)"
                    + " interaction=\(media.scores.interaction)"
            )
        }

        // The answer goes into its working island: handed over with its fold, or left streaming by a quit.
        let handover = workingIslands?.takeHandover(for: run.id)
        let card = handover?.islandID ?? WorkingIslandDriver.islandID(for: run)
        let into = handover != nil || registry.surface(for: boardID)?.document[card]?.island?.document?.status == .streaming
        trace("authoring \(into ? "into" : "beside") working island id=\(card) steps=\(handover?.steps ?? 0)")
        // Written into, it needs no parent or anchor: the arrow reaching it is the conversation edge.
        let job = authoring.author(
            boardID: boardID, source: source, title: run.result.name,
            parentIslandID: into ? nil : card, anchor: nil, into: into ? card : nil,
            fold: handover.map { (statements: $0.foldStatements, rootID: $0.foldRootID) },
            reader: run.reader, form: run.form, said: run.said, video: video,
            records: answer.records, images: answer.images, instructions: instructions
        )

        if let job, let skillPlan {
            PresentationSkillRegistry.shared.rememberIsland(job.islandID, skill: skillPlan.skill.id, board: boardID)
        }
        if let job, let jev {
            let request = JevMediaRequest(brief: run.brief, agentSummary: answer.spoken,
                                          candidates: candidates)
            mediaTasks[job.id] = Task { [weak self] in
                let answers = await jev(request)
                self?.mediaLanded(jobID: job.id, answers: answers, request: request, fallback: local)
            }
        }
        return job
    }

    /// A progress card lives only while its work runs: removed (as by the person's ×) when the result landed elsewhere, kept open when it did not.
    func closeWorkingCard(_ run: WorkRun, board: UUID, landedOn island: String, ok: Bool) {
        _ = workingIslands?.takeHandover(for: run.id)
        let card = WorkingIslandDriver.islandID(for: run)
        let runTag = run.id.uuidString.lowercased().prefix(8)
        guard ok else {
            trace("working card kept run=\(runTag) card=\(card) landed_on=\(island) reason=result did not land")
            return
        }
        guard card != island, let surface = registry.surface(for: board), surface.document[card] != nil else {
            trace("working card close skipped run=\(runTag) card=\(card) landed_on=\(island) reason=no card on the board")
            return
        }
        guard case let .applied(revision) = surface.removeIsland(islandID: card), revision >= 0 else {
            trace("working card close skipped run=\(runTag) card=\(card) landed_on=\(island) reason=card not removable")
            return
        }
        trace("working card closed run=\(runTag) card=\(card) landed_on=\(island)")
    }

    /// nil when the run had no skill, returned no plan, or its skill is not registered.
    static func presentationPlan(for answer: LookupAnswer) -> PresentationPlan? {
        guard let json = answer.plan, let tag = answer.planSkill,
              let id = tag.split(separator: "@").first.map(String.init),
              let skill = PresentationSkillRegistry.shared.skill(id), !skill.isGeneral else { return nil }
        return PresentationPlan(skill: skill, json: json, missing: answer.planMissing)
    }

    private func mediaLanded(jobID: UUID, answers: JevMediaAnswers?, request: JevMediaRequest,
                             fallback: MediaJudgment) {
        mediaTasks[jobID] = nil
        let media = JevMediaDecision.decision(from: answers, candidates: request.candidates,
                                              fallback: fallback)
        let attached = media.video.map { authoring.attachVideo(jobID: jobID, brief: $0) } ?? false
        let confidence = answers?.sectionConfidence.map { "\($0)" } ?? "none"
        trace(
            "media landed source=\(media.source.rawValue) decision=\(media.decision.rawValue)"
                + " section=\(media.video?.title ?? "none") confidence=\(confidence)"
                + " attached=\(attached ? "yes" : "no")"
        )
    }

    /// Test seam. Returns immediately when none is in flight.
    public func waitForMedia(jobID: UUID) async {
        await mediaTasks[jobID]?.value
    }

    // MARK: - Someone clicked a document

    /// One `IslandAction` from a page to the voice model; with no conversation it falls back to authoring.
    /// The comprehension signal is recorded first, whatever becomes of the answer.
    @discardableResult
    public func islandAction(boardID: UUID, islandID: String, action: IslandAction) async -> AuthoringCoordinator.Job? {
        trace(
            "island action id=\(islandID) type=\(action.actionType) message=\(action.message.prefix(80))"
        )
        // A link click (`@OpenUrl`) is opened by `IslandActionRouter` and is
        // never a turn, whoever forwards it here.
        guard action.actionType != "open_url" else {
            trace("island action id=\(islandID) — open_url is not a turn")
            return nil
        }
        let parentDocument = registry.surface(for: boardID)?
            .document[islandID]?.island?.document?.text ?? ""
        guard let decision = FollowUpRouter.decide(action: action, parentDocument: parentDocument) else {
            trace("island action id=\(islandID) — nothing to follow up on")
            return nil
        }

        // A `why:` click sends the block's statements and id; a block whose text cannot be read falls back to the whole document, id included.
        let anchorText = decision.anchorBlock.flatMap {
            FollowUpRouter.blockText(for: $0, in: parentDocument)
        }
        let turnContext = anchorText ?? parentDocument
        let turnBlockID = anchorText == nil ? nil : decision.anchorBlock

        // Recorded before either path, unconditionally: questions escalated into work or declined make no run, so nothing downstream would record them.
        let anchor: Anchor = decision.anchorBlock
            .map { Anchor.block(islandID: islandID, blockID: $0) } ?? .document(islandID: islandID)
        let signal: ComprehensionSignal = decision.anchorBlock == nil
            ? decision.signal
            : .askedAbout(location: decision.question)
        do {
            try record(signal, anchor, boardID)
            trace("signal recorded \(Self.describe(signal))")
        } catch {
            trace("signal NOT recorded: \(error.localizedDescription)")
        }

        // Remember before sending: `sendTurn` suspends, and the run it causes can finish inside that suspension.
        // A question whose first-layer answer the deep run already wrote is answered at once, with no model turn.
        if serveStoredAnswer(boardID: boardID, islandID: islandID, question: decision.question) {
            return nil
        }

        let handedOver = turnBlockID.map { ClickedAnchor(islandID: islandID, blockID: $0) }
        if let handedOver {
            questionsHandedToTheConversation[handedOver] = (decision.question, Date())
        }

        if await sendTurn(decision.question, turnContext, islandID, turnBlockID) {
            trace(
                "island action routed to voice question=\(decision.question.prefix(60))"
                    + " context=\(turnContext.count) chars origin=\(islandID)"
                    + " block=\(turnBlockID ?? "none")"
            )
            return nil
        }

        // With Talk off the click is still a turn; the board's text-only pipeline takes it.
        if let sendTypedTurn, await sendTypedTurn(decision.question, turnContext, islandID, turnBlockID, boardID) {
            trace(
                "island action routed to the typed-turn lane — no live conversation"
                    + " question=\(decision.question.prefix(60)) origin=\(islandID) block=\(turnBlockID ?? "none")"
            )
            return nil
        }

        // Nothing took the turn, so no run can ever come back for it and the
        // entry would sit there quieting somebody else's question.
        if let handedOver {
            questionsHandedToTheConversation.removeValue(forKey: handedOver)
        }
        trace("island action authored directly — no live conversation, and the typed-turn lane "
              + (sendTypedTurn == nil ? "is not wired" : "did not take it"))
        return authoring.author(
            boardID: boardID,
            source: .followUp(
                question: decision.question,
                parentDocument: parentDocument,
                anchorText: anchorText
            ),
            title: decision.question,
            parentIslandID: islandID,
            anchor: IslandDocument.Anchor(islandID: islandID, block: decision.anchorBlock)
        )
    }

    /// A known answer authored as a new island outside any turn (a chat replay's recorded answer). The question is a
    /// required footer; no turn decided the camera, so the view moves there at first content.
    @discardableResult
    public func presentStructuredAnswer(boardID: UUID, question: String, detail: String) -> AuthoringCoordinator.Job? {
        let question = question.trimmingCharacters(in: .whitespacesAndNewlines)
        let detail = detail.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty, !detail.isEmpty, registry.surface(for: boardID) != nil else { return nil }
        return authoring.author(
            boardID: boardID,
            source: .lookup(brief: question, detail: detail, facts: "[]", terms: [], units: []),
            title: question, parentIslandID: nil, anchor: nil,
            questionAtEnd: question, onFirstContent: firstContentFocus(nil))
    }

    /// Expands the voice model's whole reply into an island. The turn's own `anchor` wins over the live selection, which can change meanwhile.
    /// `placement` decides mint/amend/none; with none (no turn), a new island. Never guessed from words.
    @discardableResult
    public func presentVoiceTurn(
        boardID: UUID, question: String, reply: String, context: VoiceTurnContext,
        anchor turnAnchor: IslandDocument.Anchor? = nil,
        topic: String? = nil,
        placement: Decide.Placement? = nil,
        islandID: String? = nil,
        presentation: JevAnswers.Presentation? = nil,
        explanation: Decide.Explanation? = nil,
        explainPiece: Decide.ExplainWay? = nil,
        example: String? = nil,
        requestedAt: Date? = nil,
        record: TurnRecord? = nil,
        onShown: (@MainActor (AuthoringCoordinator.Job) -> Void)? = nil
    ) -> AuthoringCoordinator.Job? {
        let writerAnswers = record?.writerAnswers ?? false
        // The picture carried for the agent's result island is not this island's.
        let presentation = presentation.map { carried -> JevAnswers.Presentation in
            var own = carried
            own.picture = nil
            return own
        }
        // The voice's line only said the answer is coming, so it is no outline.
        let reply = writerAnswers ? "" : reply
        // With `onShown` the caller is told instead.
        let shown: @MainActor (AuthoringCoordinator.Job) -> Void = onShown ?? firstContentFocus(record)
        if let subject = presentation?.twoWay,
           let job = presentTwoWayIsland(subject: subject, boardID: boardID, question: question, reply: reply,
                                         context: context, topic: topic, placement: placement, islandID: islandID,
                                         presentation: presentation,
                                         rewritesOnlySections: record?.island.rewritesOnlySections == true,
                                         onShown: shown) {
            return job
        }
        var instructions = AuthorInstructions(presentation: presentation, explanation: explanation,
                                              explainPiece: explainPiece, example: example)
        // A turn with a skill is written with the skill's recipe from what was already read, with no plan.
        let recipeSkill = presentation?.skill.flatMap { pick -> PresentationSkill? in
            guard pick.confidence >= PresentationSkill.confidenceFloor,
                  let skill = PresentationSkillRegistry.shared.skill(pick.value), !skill.isGeneral,
                  !skill.islandRecipe.isEmpty else { return nil }
            return skill
        }
        if let recipeSkill {
            instructions.recipeSkill = recipeSkill
            let material = PullRequestMaterialStore.shared.entry(board: boardID)
            instructions.changeMapIsland = Self.changeMapIsland(material, on: registry.surface(for: boardID))
            if let plan = material?.plan, PresentationSkill.normalisedID(plan.skill.id) == recipeSkill.id {
                // The plan filled on paste.
                instructions.plan = plan
                trace("presentation-skills: recipe with paste plan skill=\(recipeSkill.tag)"
                      + " missing=\(plan.missing.isEmpty ? "none" : plan.missing.joined(separator: ","))"
                      + " map=\(instructions.changeMapIsland ?? "none")")
            } else {
                let picked = material.map { entry in
                    entry.pickedDiff ?? Self.pickedDiff(entry, boardID: boardID, trace: trace)
                }
                instructions.recipeMaterial = picked
                trace("presentation-skills: recipe without plan skill=\(recipeSkill.tag)"
                      + " diff_chars=\(material?.diff.count ?? 0) picked_chars=\(picked?.count ?? 0)"
                      + " map=\(instructions.changeMapIsland ?? "none")")
            }
        }
        if let recipeSkill, let walkAnchor = recipeSkill.walkAnchor, explainPiece == .sequence,
           let example, let data = example.data(using: .utf8),
           let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           let parsed = ExampleRecord.parse(object), parsed.kind == .exchange {
            // What a party knows never blocks the island; facts X2/X3 object to are dropped.
            let repaired = parsed.withKnowsRepaired()
            let record = repaired.record
            if !repaired.dropped.isEmpty {
                trace("exchange knows repaired dropped=\(repaired.dropped.count) facts="
                      + repaired.dropped.prefix(6).joined(separator: "; "))
            }
            let findings = record.exchangeFindings(steps: record.steps, distinct: true).filter { finding in
                !ExampleRecord.isKnowsFinding(finding) && !finding.message.contains(" proves ")
            }
            if findings.isEmpty, let compiled = ExchangeCompile.compile(record, anchor: walkAnchor) {
                instructions.exchangeExample = compiled
                trace("exchange compiled section=\(walkAnchor) frames=\(compiled.frames) lost=\(compiled.lost)")
            } else {
                trace("exchange compiled none section=\(walkAnchor) findings=\(findings.count)"
                      + (findings.first.map { " first=\($0.message.prefix(160))" } ?? ""))
            }
        }
        let question = question.trimmingCharacters(in: .whitespacesAndNewlines)
        let gist = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty, !gist.isEmpty || writerAnswers else {
            trace("voice turn island — nothing to present")
            return nil
        }
        guard let coordinator = registry.surface(for: boardID) else {
            trace("voice turn island — board \(boardID.uuidString.prefix(8)) is not open")
            return nil
        }
        let usedPrepared = PreparedFlag()
        let reveal: @MainActor (AuthoringCoordinator.Job) -> Void
        let presents = PullRequestMaterialStore.shared.entry(board: boardID)
            .flatMap { PresentationSkillRegistry.shared.skill(presenting: $0.pr) }
        if let requestedAt, let recipe = recipeSkill, let presents,
           PresentationSkill.normalisedID(recipe.id) == PresentationSkill.normalisedID(presents.id) {
            reveal = { [trace] job in
                let ms = Int(Date().timeIntervalSince(requestedAt) * 1000)
                let store = PullRequestMaterialStore.shared
                if let pr = store.entry(board: job.boardID)?.pr {
                    store.noteOverview(pr: pr, board: job.boardID, shownMs: ms)
                }
                trace(store.overviewTraceLine(board: job.boardID, shownAfterYesMs: ms, prepared: usedPrepared.value))
                shown(job)
            }
        } else {
            reveal = shown
        }
        // One overview island per skill subject: while a job writes it, a second turn is shown that island instead.
        if let recipeSkill, case .newIsland? = placement,
           let island = Self.skillIslandInFlight(skill: recipeSkill.id, boardID: boardID, on: coordinator) {
            trace("paste overview: island \(island) is being written; no second job skill=\(recipeSkill.tag)")
            // The plan's walk names the reserved id, which is never minted:
            // it plays on the island being written.
            if let islandID { PresentationSkillRegistry.shared.redirectWalk(from: islandID, to: island) }
            if TurnRecord.movesView(record, to: islandID ?? island) { focusIsland(boardID, island) }
            return nil
        }
        let job: AuthoringCoordinator.Job?
        let selection = turnAnchor.flatMap { amendable($0.islandID, on: coordinator) ? $0 : nil }
            ?? coordinator.selectedAnchor
        let target: (island: String, block: String?, anchored: Bool)?
        switch placement {
        case .none?:
            trace("voice turn island — the plan places no island")
            return nil
        case .newIsland?, nil:
            target = nil
        case let .amend(address)?:
            if amendable(address.surface, on: coordinator),
               let text = coordinator.document[address.surface]?.island?.document?.text {
                // A block the document does not have is no anchor.
                let block = address.part.flatMap { OpenUILang.statementIDs(in: text).contains($0) ? $0 : nil }
                target = (address.surface, block, selection?.islandID == address.surface)
            } else {
                // Backstop: Decide offers only islands that take an answer.
                trace("voice turn island — amend target \(address.surface) is not amendable, minting instead")
                target = nil
            }
        }
        if let target, let document = coordinator.document[target.island]?.island?.document {
            let subject = target.island
            trace("voice turn island amends id=\(subject) context=\(context.blocks.count)")
            // A click recorded its own row; only a spoken question is recorded here.
            if let block = target.block {
                let clicked = ClickedAnchor(islandID: subject, blockID: block)
                if let clickedQuestion = takeClickedQuestion(clicked, at: Date()) {
                    trace("signal already recorded by the click — \(clickedQuestion.prefix(60))")
                } else {
                    recordAsked(question, islandID: subject, blockID: block, boardID: boardID)
                }
            }
            let anchored = target.anchored
            // Once a selection's question is answered, the next question is placed on its own merits.
            let answered: @MainActor (AuthoringCoordinator.Job) -> Void = { job in
                reveal(job)
                if anchored { coordinator.clearSelection(in: job.islandID) }
            }
            // No `questionAtEnd`: the answer is its own section, and a footer would read as the start of the next.
            // An amendment of the skill island marks it "being written" until it lands.
            let skills = PresentationSkillRegistry.shared
            let skillIsland = skills.boardContext(boardID)?.islandID == subject
            var amendFinished: (@MainActor (AuthoringCoordinator.Job, Bool) -> Void)?
            if skillIsland { amendFinished = { job, _ in skills.setWriting(job.islandID, false) } }
            job = authoring.author(
                boardID: boardID,
                source: .amend(existingDocument: document.text, question: question,
                               anchorBlockID: target.block,
                               material: .voiceTurn(outline: gist, context: context)),
                title: coordinator.document[subject]?.label ?? question,
                parentIslandID: nil, anchor: nil, into: subject,
                topic: topic, instructions: instructions, onFirstContent: answered,
                onFinished: amendFinished)
            if skillIsland, job != nil { skills.setWriting(subject, true) }
        } else {
            trace("voice turn island new context=\(context.blocks.count)")
            // The overview written ahead from the paste plan lands at once.
            var prepared: AuthoringRunner.Outcome?
            var preparedKey: String?
            var onFinished: (@MainActor (AuthoringCoordinator.Job, Bool) -> Void)?
            if let plan = instructions.plan, let recipe = recipeSkill, let presents,
               PresentationSkill.normalisedID(recipe.id) == PresentationSkill.normalisedID(presents.id),
               let key = Self.overviewKey(PullRequestMaterialStore.shared.entry(board: boardID), boardID: boardID) {
                prepared = authoring.takePrepared(key)
                // A call still writing it ahead is attached to, never duplicated.
                let running = prepared == nil && authoring.isPreparing(key)
                if running { preparedKey = key }
                usedPrepared.value = prepared != nil || running
                trace("paste overview: prepared island "
                      + (prepared != nil ? "used" : running ? "attached, still being written" : "not ready")
                      + " key=\(key)")
                // Two passes: this one writes the first sections; the second adds the rest into the same island.
                instructions.sections = (instructions.plan?.skill ?? recipeSkill)?.presentation.firstPass
                let passStarted = Date()
                let wasPrepared = prepared != nil || running
                onFinished = { [weak self] job, ok in
                    guard let self else { return }
                    if !wasPrepared, let pr = PullRequestMaterialStore.shared.entry(board: boardID)?.pr {
                        PullRequestMaterialStore.shared.noteOverview(
                            pr: pr, board: boardID, islandMs: Int(Date().timeIntervalSince(passStarted) * 1000))
                    }
                    guard ok else {
                        PresentationSkillRegistry.shared.setWriting(job.islandID, false)
                        self.trace("paste overview: pass 1 failed id=\(job.islandID); no second pass")
                        return
                    }
                    // The walks are a step of the turn plan (`TurnPlan.skillSection`), not started here.
                    self.trace("paste overview: pass 1 on the board id=\(job.islandID)")
                    self.startOverviewSecondPass(boardID: boardID, islandID: job.islandID, plan: plan,
                                                 outline: gist, context: context, topic: topic)
                }
            }
            // A pack's island written from its recipe lands on the pack's `lands_on` section.
            if onFinished == nil, let recipe = recipeSkill, let anchor = recipe.presentation.landsOn {
                let reveal = revealSection
                let surfaces = registry
                let log = trace
                let tag = recipe.tag
                onFinished = { (job: AuthoringCoordinator.Job, ok: Bool) in
                    PresentationSkillRegistry.shared.setWriting(job.islandID, false)
                    let text = surfaces.surface(for: job.boardID)?.document[job.islandID]?.island?.document?.text ?? ""
                    let has = ok && text.contains("Part(\"" + anchor + "\"")
                    // An opening that walks its first section keeps the view on the walk until it ends.
                    let walkOwnsView = has && Self.openingWalkOwnsView(recipe, text: text)
                    if has, !walkOwnsView { reveal?(job.boardID, job.islandID, anchor) }
                    if ok, let record = SourceRecordStore.shared.record(board: job.boardID),
                       let fixed = record.headerYearRepair(text) {
                        surfaces.surface(for: job.boardID)?.updateDocument(islandID: job.islandID, journal: true,
                                                                           title: nil) { document in
                            document.text = SourceRecord.replacingHeader(in: document.text, with: fixed.header)
                        }
                        log("source island header year repaired island=" + job.islandID + " was=" + fixed.was
                            + " now=" + fixed.now + " basis=" + fixed.basis)
                    }
                    log("pack island landed skill=" + tag + " island=" + job.islandID + " ok=" + (ok ? "yes" : "no")
                        + " revealed=" + (walkOwnsView ? "after_walk" : has ? anchor : "none") + " path=recipe")
                }
            }
            // A companion island never moves the view: the whiteboard stays where the person is looking.
            let companionOf = presentation?.companionOf.flatMap { coordinator.document[$0] != nil ? $0 : nil }
            if let companionOf {
                onFinished = nil
                trace("companion island placed beside=\(companionOf) camera=kept")
            }
            let firstContent: @MainActor (AuthoringCoordinator.Job) -> Void
            if companionOf == nil {
                firstContent = reveal
            } else {
                let shown = onShown
                let registry = registry
                let main = companionOf
                firstContent = { job in
                    if let main {
                        let on = registry.surface(for: job.boardID)?.presentSplit(main: main, companion: job.islandID)
                            ?? false
                        Trace.line("companion island split=\(on ? "on" : "refused") main=\(main) id=\(job.islandID)")
                    }
                    shown?(job)
                }
            }
            // No question at the end: the voice's words lead the island.
            // A pack that reads one source writes its opening from its quick sources. Done here because `withPackDeepWork` sets the two-way subject after `decide()` copied the presentation.
            var authorContext = context
            if let recipe = recipeSkill, companionOf == nil, !recipe.presentation.quickSources.isEmpty,
               recipe.subjects.contains(PresentationSkill.documentSubject) {
                authorContext = quickContext(skill: recipe, boardID: boardID, context: context)
            }
            job = authoring.author(
                boardID: boardID,
                source: .voiceTurn(question: question, outline: gist, context: authorContext),
                title: question, parentIslandID: companionOf, anchor: nil, mintAs: islandID,
                topic: topic, instructions: instructions, prepared: prepared, preparedKey: preparedKey,
                onFirstContent: firstContent, onFinished: onFinished)
            if let job, onFinished != nil { PresentationSkillRegistry.shared.setWriting(job.islandID, true) }
        }
        // A companion island is not the pack's recipe island: walks and later passes stay on the island they came from.
        if let job, let recipeSkill, presentation?.companionOf == nil {
            PresentationSkillRegistry.shared.rememberRecipeIsland(job.islandID, skill: recipeSkill.id, board: boardID)
            if PresentationSkillRegistry.shared.boardContext(boardID)?.plan == nil {
                PresentationSkillRegistry.shared.setBoardContext(recipeSkill, plan: instructions.plan, board: boardID)
            }
            PresentationSkillRegistry.shared.rememberIsland(job.islandID, skill: recipeSkill.id, board: boardID)
        }
        return job
    }

    // MARK: - The overview written ahead

    public static func overviewKey(_ entry: PullRequestMaterialStore.Entry?, boardID: UUID) -> String? {
        guard let entry else { return nil }
        return "code-change|\(boardID.uuidString.prefix(8))|\(entry.pr.shortName)"
    }

    /// Once the paste plan is filled, the overview is written in the background with no island; `presentVoiceTurn` places it. Returns false when nothing started.
    @discardableResult
    public func prepareCodeChangeOverview(boardID: UUID, plan: PresentationPlan, prose: String,
                                          done: (@MainActor (_ ms: Int, _ kept: Bool) -> Void)? = nil) -> Bool {
        let store = PullRequestMaterialStore.shared
        guard let entry = store.entry(board: boardID),
              plan.skill.presentation.prompt("overview_question") != nil,
              PresentationSkillRegistry.shared.skill(presenting: entry.pr)
                  .map({ PresentationSkill.normalisedID($0.id) == PresentationSkill.normalisedID(plan.skill.id) }) == true,
              let key = Self.overviewKey(entry, boardID: boardID) else { return false }
        if PresentationSkillRegistry.shared.boardContext(boardID)?.islandID != nil {
            trace("paste overview: not written ahead key=\(key) reason=island already on the board")
            return false
        }
        var instructions = AuthorInstructions()
        instructions.recipeSkill = plan.skill
        instructions.plan = plan
        instructions.changeMapIsland = Self.changeMapIsland(entry, on: registry.surface(for: boardID))
        // First pass only, so the island is ready within the paste wait.
        instructions.sections = plan.skill.presentation.firstPass
        let question = plan.skill.presentation.prompt("overview_question", filling: entry.pr.promptValues)
            ?? entry.pr.url
        let blocks = prose.isEmpty ? "" : "Subject kind: \(entry.pr.kind.rawValue). Subject text:\n"
            + PastedContent.clipped(prose, to: 12_000)
        let context = VoiceTurnContext(blocks: blocks)
        let source = AuthoringRunner.Request.Source.voiceTurn(
            question: question, outline: plan.voiceGist, context: context)
        return authoring.prepare(key: key, boardID: boardID, source: source, instructions: instructions) {
            [weak self] ms, kept in
            done?(ms, kept)
            guard kept, let self, let first = self.authoring.peekPrepared(key) else { return }
            self.authoring.prepare(key: Self.secondPassKey(key), boardID: boardID,
                                   source: Self.secondPassSource(first.text, plan: plan, outline: plan.voiceGist,
                                                                 context: context),
                                   instructions: Self.secondPassInstructions(plan, changeMap: instructions.changeMapIsland)) {
                ms, kept in
                PullRequestMaterialStore.shared.noteOverview(pr: entry.pr, board: boardID, pass2Ms: ms)
                Trace.line("paste overview: pass 2 written ahead pr=\(entry.pr.shortName) ms=\(ms) kept=\(kept)")
            }
        }
    }

    /// The key the second pass of an overview is written ahead under.
    static func secondPassKey(_ key: String) -> String { key + "|pass2" }

    static func secondPassSections(_ skill: PresentationSkill) -> [String] {
        skill.sectionAnchors.filter { !skill.presentation.firstPass.contains($0) }
    }

    static func secondPassInstructions(_ plan: PresentationPlan, changeMap: String?) -> AuthorInstructions {
        var instructions = AuthorInstructions()
        instructions.recipeSkill = plan.skill
        instructions.plan = plan
        instructions.changeMapIsland = changeMap
        instructions.sections = secondPassSections(plan.skill)
        instructions.addsSections = true
        return instructions
    }

    static func secondPassSource(_ document: String, plan: PresentationPlan, outline: String,
                                 context: VoiceTurnContext) -> AuthoringRunner.Request.Source {
        let named = secondPassSections(plan.skill).map { "#" + $0 }.joined(separator: ", ")
        return .amend(existingDocument: document, question: "Add the sections \(named) from the plan.",
                      anchorBlockID: nil, material: .voiceTurn(outline: outline, context: context))
    }

    /// The overview's second pass, into the island the first pass wrote. The island stays "being written" until it ends.
    private func startOverviewSecondPass(boardID: UUID, islandID: String, plan: PresentationPlan,
                                         outline: String, context: VoiceTurnContext, topic: String?) {
        let skills = PresentationSkillRegistry.shared
        guard let coordinator = registry.surface(for: boardID),
              let document = coordinator.document[islandID]?.island?.document,
              !Self.secondPassSections(plan.skill).isEmpty else {
            skills.setWriting(islandID, false)
            return
        }
        let store = PullRequestMaterialStore.shared
        let key = Self.overviewKey(store.entry(board: boardID), boardID: boardID).map(Self.secondPassKey)
        let prepared = key.flatMap { authoring.takePrepared($0) }
        let running = prepared == nil && key.map { authoring.isPreparing($0) } == true
        trace("paste overview: pass 2 " + (prepared != nil ? "written ahead, landing" : running
                                           ? "attached, still being written" : "written now") + " id=\(islandID)")
        let started = Date()
        let wasAhead = prepared != nil || running
        let job = authoring.author(
            boardID: boardID,
            source: Self.secondPassSource(document.text, plan: plan, outline: outline, context: context),
            title: coordinator.document[islandID]?.label ?? plan.skill.id,
            parentIslandID: nil, anchor: nil, into: islandID, topic: topic,
            instructions: Self.secondPassInstructions(plan, changeMap: Self.changeMapIsland(store.entry(board: boardID),
                                                                                             on: coordinator)),
            prepared: prepared, preparedKey: running ? key : nil,
            onFinished: { [trace] job, ok in
                skills.setWriting(job.islandID, false)
                if !wasAhead, let pr = store.entry(board: boardID)?.pr {
                    store.noteOverview(pr: pr, board: boardID, pass2Ms: Int(Date().timeIntervalSince(started) * 1000))
                }
                trace(store.passesTraceLine(board: boardID, pass2Kept: ok))
            })
        if job == nil { skills.setWriting(islandID, false) }
    }

    static func skillIslandInFlight(skill: String, boardID: UUID, on coordinator: any IslandSurface) -> String? {
        let skills = PresentationSkillRegistry.shared
        guard let context = skills.boardContext(boardID),
              PresentationSkill.normalisedID(context.skill.id) == PresentationSkill.normalisedID(skill),
              let island = context.islandID, coordinator.document[island] != nil else { return nil }
        let streaming = coordinator.document[island]?.island?.document?.status == .streaming
        return skills.isWriting(island) || streaming ? island : nil
    }

    /// The material's diff cut to the top ranked hunks within the author's budget, with the pasted PR's text for the ranking when it was read.
    static func pickedDiff(_ entry: PullRequestMaterialStore.Entry, boardID: UUID,
                           trace: (String) -> Void) -> String {
        guard !entry.diff.isEmpty else { return "" }
        let pick = DiffPick.pick(diff: entry.diff, cards: entry.cards, prose: "",
                                 budget: AuthorInstructions.materialLimit)
        trace(pick.traceLine)
        PullRequestMaterialStore.shared.setPickedDiff(pick.text, pr: entry.pr, board: boardID)
        return pick.text
    }

    static func changeMapIsland(_ material: PullRequestMaterialStore.Entry?, on surface: (any IslandSurface)?)
        -> String? {
        guard let island = material?.mapIsland, let surface, surface.document[island] != nil else { return nil }
        return island
    }

    /// Still on the board and takes an answer.
    private func amendable(_ islandID: String, on coordinator: any IslandSurface) -> Bool {
        coordinator.document[islandID]?.island?.document?.takesAnswer ?? false
    }

    // MARK: - The deep run writes its plan as it goes

    /// One background run of a presentation skill whose plan fields land
    /// on the board's skill island while it works.
    struct DeepRun {
        var boardID: UUID
        var islandID: String
        var skill: PresentationSkill
        var startedAt: Date
        /// "Answer now, go deeper": the subject of the general plan this run fills (`GeneralPlanStore`). `nil` on a skill island's deep run.
        var twoWay: String? = nil
        /// The pull request this run explains (short name); only fields of this PR go into the board's plan.
        var subject: String? = nil
        /// The agent's text not yet read for field blocks.
        var buffer = ""
        /// The fields merged into the board's plan, in order.
        var merged: [String] = []
        /// Sections waiting for a rewrite from the merged fields.
        var pending: [String] = []
        /// The rewrite being written into the island.
        var job: AuthoringCoordinator.Job?
        /// The run's whole plan, waiting for the rewrite in flight.
        var finalLanding: (@MainActor () -> Void)?
        /// The failure line, waiting for the island to be free.
        var failureLine: String?
        /// A retry is waiting for a walk to end.
        var waitsForWalk = false
        /// A skill subject's deep run holds each checked field block, by name, as JSON; landed if the run ends early.
        var kept: [String: String] = [:]
    }

    static let planFieldOpen = PlanFieldBlocks.open
    static let planFieldClose = PlanFieldBlocks.close

    /// The complete field blocks in `buffer`, and the text after the last
    /// one, which may hold a block still being written.
    static func planFieldBlocks(in buffer: String) -> (fields: [(name: String, json: String)], rest: String) {
        PlanFieldBlocks.parse(buffer)
    }

    /// A background run's stream event. A field block the agent wrote is merged into the board's plan, and the
    /// sections it feeds are rewritten in place on the skill island. Every other event is ignored here.
    public func deepRunEvent(_ run: WorkRun, _ event: AgentStreamEvent) {
        guard case let .text(text) = event.kind, case let .board(boardID, _) = run.scope else { return }
        if let subject = run.presentation?.twoWay {
            twoWayRunText(run, text: text, subject: subject, boardID: boardID)
            return
        }
        // Nothing is written into the live island while it works; the whole plan lands at the end, and kept fields cover an early stop.
        if let subject = PresentationSkillRegistry.shared.deepRunSubject(run.id) {
            keepDeepFields(run, text: text, subject: subject, boardID: boardID)
        }
    }

    /// Keeps each complete field block that names a field of the skill's plan, parses, and keeps a located claim
    /// (`GeneralPlanStore.shown`). Tool activity is not a field and is never kept.
    func keepDeepFields(_ run: WorkRun, text: String, subject: PresentationSkillRegistry.DeepSubject, boardID: UUID) {
        guard deepRuns[run.id] != nil || text.contains(Self.planFieldOpen) else { return }
        let skillID = subject.skill.split(separator: "@").first.map(String.init) ?? subject.skill
        guard let skill = PresentationSkillRegistry.shared.skill(skillID) else { return }
        var deep = deepRuns[run.id] ?? DeepRun(boardID: boardID, islandID: "", skill: skill, startedAt: run.startedAt,
                                              subject: subject.subject)
        let parsed = Self.planFieldBlocks(in: deep.buffer + text)
        deep.buffer = parsed.rest
        let known = Set(skill.planFieldNames + skill.contractRequired)
        for field in parsed.fields {
            guard known.contains(field.name),
                  let value = try? JSONSerialization.jsonObject(with: Data(field.json.utf8), options: [.fragmentsAllowed]),
                  let shown = GeneralPlanStore.shown(field: field.name, value: value, skillID: skill.id),
                  Self.hasContent(shown),
                  let data = try? JSONSerialization.data(withJSONObject: shown, options: [.sortedKeys, .fragmentsAllowed])
            else {
                trace("deep run field not kept run=\(run.id.uuidString.lowercased().prefix(8)) name=\(field.name)")
                continue
            }
            let json = String(decoding: data, as: UTF8.self)
            deep.kept[field.name] = json
            if !deep.merged.contains(field.name) { deep.merged.append(field.name) }
            trace("deep run field kept run=\(run.id.uuidString.lowercased().prefix(8)) name=\(field.name)"
                  + " chars=\(json.count) subject=\(subject.subject)")
        }
        deepRuns[run.id] = deep
    }

    /// Rewrites the sections waiting for it, one job at a time, when the
    /// island is not being written. Tries again shortly while it is.
    func rewriteDeepSections(_ runID: UUID) {
        guard var deep = deepRuns[runID], deep.job == nil else { return }
        guard let coordinator = registry.surface(for: deep.boardID),
              let document = coordinator.document[deep.islandID]?.island?.document else {
            deepRuns[runID] = nil
            return
        }
        let busy = document.status == .streaming || PresentationSkillRegistry.shared.isWriting(deep.islandID)
        if busy, !deep.pending.isEmpty || deep.failureLine != nil {
            Task { @MainActor [weak self] in
                try? await sleepWithoutStalling(for: .seconds(2))
                self?.rewriteDeepSections(runID)
            }
            return
        }
        if let line = deep.failureLine {
            deep.failureLine = nil
            deepRuns[runID] = deep
            coordinator.updateDocument(islandID: deep.islandID, journal: true, title: nil) {
                $0.text = Self.appendingFailureLine(line, to: $0.text)
            }
            trace("deep run failure line shown island=\(deep.islandID)")
            if deep.pending.isEmpty { deepRuns[runID] = nil; return }
        }
        guard !deep.pending.isEmpty, let plan = deepPlan(deep) else { return }
        // A layer the person has not asked for stays off the island; its field waits in the plan.
        let waiting = deep.skill.onRequestSections.filter { !document.text.contains("Part(\"\($0)\"") }
        deep.pending.removeAll { waiting.contains($0) }
        var sections = deep.skill.sectionAnchors.filter(deep.pending.contains)
        // The section holding a playing Loop is rewritten after the walk ends.
        if let held = playingLoopSection(boardID: deep.boardID, islandID: deep.islandID), sections.contains(held) {
            sections.removeAll { $0 == held }
            if !deep.waitsForWalk {
                deep.waitsForWalk = true
                trace("deep run section waits for the walk island=\(deep.islandID) section=\(held)")
                Task { @MainActor [weak self] in
                    try? await sleepWithoutStalling(for: .seconds(2))
                    guard var waiting = self?.deepRuns[runID] else { return }
                    waiting.waitsForWalk = false
                    self?.deepRuns[runID] = waiting
                    self?.rewriteDeepSections(runID)
                }
            }
        }
        guard !sections.isEmpty else {
            deepRuns[runID] = deep
            return
        }
        deep.pending.removeAll { sections.contains($0) }
        var instructions = AuthorInstructions()
        instructions.recipeSkill = deep.skill
        instructions.plan = plan
        instructions.sections = sections
        instructions.fieldStatus = deep.twoWay.flatMap { GeneralPlanStore.shared.statusLine(subject: $0) }
        instructions.rewritesOnlySections = true
        instructions.changeMapIsland = deep.twoWay != nil ? nil
            : Self.changeMapIsland(PullRequestMaterialStore.shared.entry(board: deep.boardID), on: coordinator)
        let named = sections.map { "#" + $0 }.joined(separator: ", ")
        let started = Date()
        let job = authoring.author(
            boardID: deep.boardID,
            source: .amend(existingDocument: document.text, question: "Rewrite the sections \(named) from the plan.",
                           anchorBlockID: nil, material: .voiceTurn(outline: "", context: VoiceTurnContext())),
            title: coordinator.document[deep.islandID]?.label ?? deep.skill.id,
            parentIslandID: nil, anchor: nil, into: deep.islandID, instructions: instructions,
            onFinished: { [weak self] job, ok in
                PresentationSkillRegistry.shared.setWriting(job.islandID, false)
                guard let self else { return }
                self.trace("deep run sections rewritten island=\(job.islandID) sections=\(sections.joined(separator: ","))"
                           + " ok=\(ok) ms=\(Int(Date().timeIntervalSince(started) * 1000))")
                guard var deep = self.deepRuns[runID] else { return }
                deep.job = nil
                self.deepRuns[runID] = deep
                if let final = deep.finalLanding {
                    self.deepRuns[runID] = nil
                    Task { @MainActor in final() }
                    return
                }
                self.rewriteDeepSections(runID)
            })
        guard let job else {
            trace("deep run sections not rewritten island=\(deep.islandID) reason=no authoring job")
            deepRuns[runID] = deep
            return
        }
        PresentationSkillRegistry.shared.setWriting(job.islandID, true)
        deep.job = job
        deepRuns[runID] = deep
        trace("deep run sections rewriting island=\(deep.islandID) sections=\(sections.joined(separator: ","))")
    }

    /// The section of `islandID` that holds the Loop a walk is playing, or `nil` when no walk plays a Loop there.
    func playingLoopSection(boardID: UUID, islandID: String) -> String? {
        guard let loop = playingLoop?(boardID), loop.islandID == islandID,
              let document = registry.surface(for: boardID)?.document[islandID]?.island?.document else { return nil }
        return Self.section(holding: loop.statementID, in: document.text)
    }

    /// The anchor of the `Part` whose blocks reach `statement`, directly or
    /// through other statements.
    static func section(holding statement: String, in document: String) -> String? {
        var lines: [String: String] = [:]
        for raw in document.split(separator: "\n") {
            let line = String(raw)
            if let id = OpenUILang.statementID(of: line) { lines[id] = line }
        }
        func names(_ line: String) -> [String] {
            line.split { !($0.isLetter || $0.isNumber || $0 == "_") }.map(String.init)
        }
        for (id, line) in lines {
            guard let anchor = MandatoryParts.partAnchors(in: line).first else { continue }
            var seen: Set<String> = [id]
            var queue = [id]
            while let next = queue.popLast() {
                if next == statement { return anchor }
                for name in names(lines[next] ?? "") where lines[name] != nil && seen.insert(name).inserted {
                    queue.append(name)
                }
            }
        }
        return nil
    }

    /// The streamed value of a field wins over the final report's; the missing list is rechecked on the merged plan.
    func withStreamedFields(_ run: WorkRun, answer: LookupAnswer) -> LookupAnswer {
        guard let deep = deepRuns[run.id], !deep.kept.isEmpty, answer.planSkill != nil else { return answer }
        var fields: [String: Any] = [:]
        for (name, json) in deep.kept {
            if let value = try? JSONSerialization.jsonObject(with: Data(json.utf8), options: [.fragmentsAllowed]) {
                fields[name] = value
            }
        }
        let allowed = Set(deep.skill.planFieldNames + deep.skill.contractRequired)
        let merged = PlanFieldBlocks.merged(plan: answer.plan ?? "{}", fields: fields, allowed: allowed, overwrite: true)
        guard !merged.changed.isEmpty, let json = merged.json else { return answer }
        var next = answer
        next.plan = json
        let object = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any]
        next.planMissing = deep.skill.missingPlanFields(object)
        trace("deep run streamed fields merged run=\(run.id.uuidString.lowercased().prefix(8))"
              + " fields=\(merged.changed.joined(separator: ","))"
              + " missing=\(next.planMissing.isEmpty ? "none" : next.planMissing.joined(separator: ","))")
        return next
    }

    /// Two jobs never write into one island: the final plan waits for a rewrite in flight, returned here; nil lands at once.
    private func deferFinalLanding(_ run: WorkRun, answer: LookupAnswer) -> AuthoringCoordinator.Job? {
        guard var deep = deepRuns[run.id] else { return nil }
        guard let inFlight = deep.job else {
            deepRuns[run.id] = nil
            return nil
        }
        deep.finalLanding = { [weak self] in _ = self?.lookupAnswered(run, answer: answer) }
        deepRuns[run.id] = deep
        trace("deep run final plan waits for the field rewrite run=\(run.id.uuidString.lowercased().prefix(8))")
        return inFlight
    }

    /// The deep run failed or stopped. Merged fields stay; the island says in one line what was not checked.
    /// Returns the unchecked plan fields, or `nil` when the run was not a deep run of the board's skill island.
    public func deepRunFailed(_ run: WorkRun, reason: String) -> [String]? {
        guard case let .board(boardID, _) = run.scope else { return nil }
        if let subject = run.presentation?.twoWay {
            return twoWayRunFailed(run, reason: reason, subject: subject, boardID: boardID)
        }
        // The live explanation island is not written.
        guard let subject = PresentationSkillRegistry.shared.deepRunSubject(run.id),
              let skill = PresentationSkillRegistry.shared.skill(subject.skill.split(separator: "@").first.map(String.init) ?? "")
        else { return nil }
        let kept = deepRuns.removeValue(forKey: run.id)?.kept ?? [:]
        let missing = skill.contractRequired.filter { kept[$0] == nil }
        let unchecked = missing.map { $0.replacingOccurrences(of: "_", with: " ") }
        let landed = kept.isEmpty ? nil : landKeptFields(run, reason: reason, kept: kept, missing: missing,
                                                         unchecked: unchecked, skill: skill, subject: subject)
        if landed == nil { PresentationSkillRegistry.shared.finishSkillRun(run.id, reason: "failed") }
        else { keptOnFailure.insert(run.id) }
        // A stopped run's queued questions are cleared so the next run never gets them.
        PresentationSkillRegistry.shared.dropDeepQuestions(run: run.id, board: boardID,
                                                           reason: "deep run failed: \(reason.prefix(60))")
        trace("deep run failed reason=\(reason.prefix(80)) subject=\(subject.subject)"
              + " kept=\(kept.isEmpty ? "none" : kept.keys.sorted().joined(separator: ","))"
              + " island=\(landed.map { "deep-dive \($0.islandID)" } ?? "untouched")")
        _ = boardID
        return unchecked
    }

    /// A field value with something in it: not null, and not an empty
    /// string, list or object.
    static func hasContent(_ value: Any) -> Bool {
        switch value {
        case is NSNull: false
        case let text as String: !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case let list as [Any]: !list.isEmpty
        case let object as [String: Any]: !object.isEmpty
        default: true
        }
    }

    var keptOnFailure: Set<UUID> = []

    public func keptFindings(of runID: UUID) -> Bool { keptOnFailure.contains(runID) }

    /// The fields a stopped deep run wrote, as a partial plan: into working memory and onto a deep-dive island
    /// of their own, with the unchecked fields named. The live explanation island is not written.
    private func landKeptFields(_ run: WorkRun, reason: String, kept: [String: String], missing: [String],
                                unchecked: [String], skill: PresentationSkill,
                                subject: PresentationSkillRegistry.DeepSubject) -> AuthoringCoordinator.Job? {
        let body = kept.keys.sorted().map { "\"\($0)\": \(kept[$0]!)" }.joined(separator: ", ")
        let plan = PresentationPlan(skill: skill, json: "{" + body + "}", missing: missing)
        writeDeepMemory(subject: subject, plan: plan, answers: nil)
        let how = run.stoppedAtLimit ? "timed out" : "stopped"
        let notChecked = unchecked.isEmpty ? "" : " It did not check: " + unchecked.joined(separator: ", ") + "."
        let answer = LookupAnswer(
            spoken: "The deeper check \(how) before it finished; this is what it found so far.\(notChecked)",
            detail: "The background check \(how) before it finished (\(reason)). Show only the fields below, "
                + "as found so far, and say plainly which were not checked.\(notChecked)\n\n" + plan.json,
            mode: .explanation)
        return buildDeepDiveIsland(subject: subject, plan: plan, answer: answer, run: run, questions: [], answers: nil,
                                   finished: false)
    }

    // MARK: - The deep run ends

    struct DeepFollowUp {
        var subject: PresentationSkillRegistry.DeepSubject
        var plan: PresentationPlan
        var questions: [String]
        var answer: LookupAnswer
        var run: WorkRun
    }

    /// The deep run ended with its plan. Its analysis goes to the board's working memory. With queued questions,
    /// the same agent session is resumed with them; else the deep-dive island is built. The live island is never written.
    func deepRunEnded(_ run: WorkRun, answer: LookupAnswer, plan: PresentationPlan,
                      subject: PresentationSkillRegistry.DeepSubject) -> AuthoringCoordinator.Job? {
        let skills = PresentationSkillRegistry.shared
        let runTag = run.id.uuidString.lowercased().prefix(8)
        writeDeepMemory(subject: subject, plan: plan, answers: nil)
        // Queued questions stay until a path answers them; none is dropped here.
        let questions = skills.peekDeepQuestions(board: subject.board, run: run.id)
        // The skill's contract says whether the run is done when the agent stops or after queued questions are answered.
        let waits = skills.skillRun(forRun: run.id)?.contract.waitsForQueuedQuestions ?? false
        if waits, !questions.isEmpty, let resume = resumeDeepRun {
            let lead = plan.skill.presentation.prompt("deep_resume") ?? ""
            let message = ([lead] + questions.enumerated().map { "\($0.offset + 1). \($0.element)" })
                .filter { !$0.isEmpty }.joined(separator: "\n")
            skills.expectNextPhase(of: run.id, task: run.taskID)
            if let resumed = resume(run, message) {
                deepFollowUps[run.taskID] = DeepFollowUp(subject: subject, plan: plan, questions: questions,
                                                         answer: answer, run: run)
                trace("deep run resumed run=\(runTag) resumed=\(resumed.uuidString.lowercased().prefix(8))"
                      + " task=\(run.taskID.uuidString.lowercased().prefix(8)) questions=\(questions.count)"
                      + " subject=\(subject.subject)")
                return nil
            }
            skills.cancelNextPhase(task: run.taskID)
            trace("deep run not resumed run=\(runTag) questions=\(questions.count) reason=the session cannot resume")
        }
        return buildDeepDiveIsland(subject: subject, plan: plan, answer: answer, run: run,
                                   questions: questions, answers: nil)
    }

    func deepFollowUpAnswered(_ run: WorkRun, answer: LookupAnswer, pending: DeepFollowUp) -> AuthoringCoordinator.Job? {
        let answers = pending.questions.enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: "\n")
            + "\n\n" + answer.detail
        trace("deep run resumed answered run=\(run.id.uuidString.lowercased().prefix(8))"
              + " questions=\(pending.questions.count) chars=\(answer.detail.count) subject=\(pending.subject.subject)")
        writeDeepMemory(subject: pending.subject, plan: pending.plan, answers: answers)
        return buildDeepDiveIsland(subject: pending.subject, plan: pending.plan, answer: answer, run: run,
                                   questions: pending.questions, answers: answers)
    }

    /// Writes the deep run's full analysis into working memory and the skill registry, bound to the subject,
    /// its revision and the skill version.
    func writeDeepMemory(subject: PresentationSkillRegistry.DeepSubject, plan: PresentationPlan, answers: String?) {
        let skills = PresentationSkillRegistry.shared
        var result = skills.deepResult(board: subject.board).flatMap { $0.subject == subject ? $0 : nil }
            ?? PresentationSkillRegistry.DeepResult(subject: subject, plan: plan)
        result.plan = plan
        if let answers { result.answers = answers }
        skills.setDeepResult(result, board: subject.board)
        var text = "Deep dive analysis of \(subject.subject), revision \(subject.revision), skill \(subject.skill).\n"
            + plan.json
        if let answers { text += "\nAnswers to the queued questions:\n" + answers }
        authoring.workingMemory?.upsert(boardID: subject.board, id: subject.memoryID, text: text, source: "deep-dive")
        trace("deep run working memory written board=\(subject.board.uuidString.prefix(8)) id=\(subject.memoryID)"
              + " chars=\(text.count) memory=\(authoring.workingMemory == nil ? "none" : "cache")")
    }

    /// How many times a same-island rewrite is tried before it gives up.
    static let deepFillAttempts = 3

    func fillLiveIsland(subject: PresentationSkillRegistry.DeepSubject, plan: PresentationPlan,
                        island: String?, run: WorkRun, attempt: Int = 1, questions: [String] = [],
                        answers: String? = nil, questionRetried: Bool = false) {
        let runTag = run.id.uuidString.lowercased().prefix(8)
        let skill = plan.skill
        let fields = ((try? JSONSerialization.jsonObject(with: Data(plan.json.utf8))) as? [String: Any])?.keys.sorted() ?? []
        trace("deep fill start run=\(runTag) attempt=\(attempt) skill=\(skill.tag) subject=\(subject.subject)"
              + " island=\(island ?? "none") plan_fields=\(fields.joined(separator: ","))"
              + " missing=\(plan.missing.joined(separator: ","))")
        if attempt == 1, let field = skill.sketchField {
            if let value = Self.planValue(field, json: plan.json) {
                let drawn = drawSketchField(field, value: value, skill: skill, boardID: subject.board,
                                            walkPlanJSON: plan.json)
                trace("deep fill sketch run=\(runTag) field=\(field) drawn=\(drawn)"
                      + " shape=\(value is [String: Any] ? "object" : "other") hook=\(drawSketch == nil ? "none" : "set")")
            } else {
                trace("deep fill sketch skipped run=\(runTag) field=\(field) reason=field missing from plan")
            }
        }
        // An early return closes the working card and clears the questions.
        func skipped(_ island: String?) {
            if let island { closeWorkingCard(run, board: subject.board, landedOn: island, ok: false) }
            answerLeftoverQuestions(questions, board: subject.board, plan: plan, island: island,
                                    reason: "deep fill skipped")
        }
        guard let island else {
            trace("deep fill island skipped run=\(runTag) reason=no live skill island on board=\(subject.board.uuidString.prefix(8))")
            skipped(nil)
            return
        }
        guard let coordinator = registry.surface(for: subject.board) else {
            trace("deep fill island skipped run=\(runTag) island=\(island) reason=board surface not loaded")
            skipped(island)
            return
        }
        guard let document = coordinator.document[island]?.island?.document else {
            trace("deep fill island skipped run=\(runTag) island=\(island) reason=island has no document")
            skipped(island)
            return
        }
        let landed = Set(fields.compactMap { skill.presentation.fields[$0] })
        // A layer the person has not asked for stays off the island.
        let allowed = skill.sectionAnchors.filter { anchor in
            !skill.onRequestSections.contains(anchor) || document.text.contains("Part(\"\(anchor)\"")
        }
        let sections = allowed.filter(landed.contains)
        // The person's own sections are never named.
        let followUpParts = Self.sectionsWritten(for: questions, in: document)
            .filter { !skill.sectionAnchors.contains($0) }
        if !questions.isEmpty, followUpParts.isEmpty {
            trace("deep fill questions dropped run=\(runTag) island=\(island) reason=no section written for them")
            answerLeftoverQuestions(questions, board: subject.board, plan: plan, island: island,
                                    reason: "no section written for them")
        }
        let queued = followUpParts.isEmpty ? [] : questions
        let rewrite = (sections.isEmpty ? allowed : sections) + followUpParts
        guard !rewrite.isEmpty else {
            trace("deep fill island skipped run=\(runTag) island=\(island) reason=skill has no sections")
            skipped(island)
            return
        }
        let before = Self.partTexts(document.text, ids: followUpParts)
        var instructions = AuthorInstructions(presentation: run.presentation)
        instructions.recipeSkill = skill
        instructions.plan = plan
        instructions.sections = rewrite
        instructions.rewritesOnlySections = true
        instructions.replacesSections = true
        instructions.changeMapIsland = Self.changeMapIsland(PullRequestMaterialStore.shared.entry(board: subject.board),
                                                            on: coordinator)
        let named = rewrite.map { "#" + $0 }.joined(separator: ", ")
        var request = "Rewrite the sections \(named) from the plan."
        if !queued.isEmpty, !followUpParts.isEmpty {
            request += " The sections " + followUpParts.map { "#" + $0 }.joined(separator: ", ")
                + " answer questions the person asked while the agent worked, from the board. In the one that"
                + " answers each question below, keep what it says and add what the plan adds. The questions: "
                + queued.enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: " ")
                + (answers.map { "\n\nThe agent's answers to them:\n" + $0 } ?? "")
        }
        let started = Date()
        let job = authoring.author(
            boardID: subject.board,
            source: .amend(existingDocument: document.text, question: request,
                           anchorBlockID: nil, material: .voiceTurn(outline: "", context: VoiceTurnContext())),
            title: coordinator.document[island]?.label ?? skill.id,
            parentIslandID: nil, anchor: nil, into: island, instructions: instructions,
            onFinished: { [weak self] job, ok in
                PresentationSkillRegistry.shared.setWriting(job.islandID, false)
                guard let self else { return }
                self.trace("deep fill island done run=\(runTag) island=\(job.islandID) ok=\(ok)"
                           + " attempt=\(attempt) ms=\(Int(Date().timeIntervalSince(started) * 1000))")
                // A failed attempt is retried below; only the last one keeps the card.
                if ok || attempt >= Self.deepFillAttempts {
                    self.closeWorkingCard(run, board: subject.board, landedOn: job.islandID, ok: ok)
                }
                // The rewrite can time out at the model server; retry with a growing pause.
                guard !ok else {
                    guard !queued.isEmpty else { return }
                    // Questions leave the queue only when the fill's own write changed a section that answers them.
                    let landed = self.registry.surface(for: subject.board)?.document[island]?.island?.document
                    let fillIsLatest = landed.map { document in
                        document.amendments.last.map {
                            $0.jobID == job.id.uuidString && $0.revision == document.revision
                        } ?? false
                    } ?? false
                    let after = landed?.text ?? ""
                    let changed = fillIsLatest && Self.partTexts(after, ids: followUpParts) != before
                    if changed || questionRetried {
                        self.answerLeftoverQuestions(queued, board: subject.board, plan: plan, island: island,
                                                     reason: changed ? "added to their sections"
                                                         : "sections unchanged after a retry")
                        return
                    }
                    self.trace("deep fill questions retry run=\(runTag) island=\(island) reason=sections unchanged")
                    self.fillLiveIsland(subject: subject, plan: plan, island: island, run: run, attempt: attempt + 1,
                                        questions: queued, answers: answers, questionRetried: true)
                    return
                }
                guard attempt < Self.deepFillAttempts else {
                    self.trace("deep fill island gave up run=\(runTag) island=\(job.islandID) attempts=\(attempt)")
                    // A queued question is never dropped.
                    if !queued.isEmpty {
                        self.answerLeftoverQuestions(queued, board: subject.board, plan: plan, island: island,
                                                     reason: "deep fill gave up")
                    }
                    return
                }
                let pause = Double(attempt) * 3
                self.trace("deep fill island retry run=\(runTag) island=\(job.islandID)"
                           + " next_attempt=\(attempt + 1) in_s=\(Int(pause))")
                Task { @MainActor [weak self] in
                    try? await sleepWithoutStalling(for: .seconds(pause))
                    self?.fillLiveIsland(subject: subject, plan: plan, island: island, run: run, attempt: attempt + 1,
                                         questions: queued, answers: answers, questionRetried: questionRetried)
                }
            })
        guard let job else {
            trace("deep fill island skipped run=\(runTag) island=\(island) reason=no authoring job")
            skipped(island)
            return
        }
        PresentationSkillRegistry.shared.setWriting(job.islandID, true)
        trace("deep fill island rewriting run=\(runTag) island=\(island) sections=\(rewrite.joined(separator: ","))"
              + " status_was=\(document.status)")
    }

    /// The sections the quick answers to `questions` added to the island, from their amendments, that the island still holds.
    static func sectionsWritten(for questions: [String], in document: IslandDocument) -> [String] {
        let asked = Set(questions.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
        guard !asked.isEmpty else { return [] }
        let present = Set(partIDs(document.text))
        var out: [String] = []
        for amendment in document.amendments
        where asked.contains(amendment.question.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) {
            for anchor in amendment.addedSections ?? [] where present.contains(anchor) && !out.contains(anchor) {
                out.append(anchor)
            }
        }
        return out
    }

    static func partIDs(_ text: String) -> [String] {
        text.components(separatedBy: "Part(\"").dropFirst().compactMap { piece in
            let id = String(piece.prefix { $0 != "\"" })
            return id.isEmpty ? nil : id
        }
    }

    static func partTexts(_ text: String, ids: [String]) -> [String: String] {
        var out: [String: String] = [:]
        for id in ids {
            guard let start = text.range(of: "Part(\"\(id)\"") else { continue }
            let rest = text[start.upperBound...]
            let end = rest.range(of: "Part(\"")?.lowerBound ?? rest.endIndex
            out[id] = String(rest[..<end])
        }
        return out
    }

    /// With a subject island on the board the result adds sections to it; otherwise it builds a deep-dive island.
    func buildDeepDiveIsland(subject: PresentationSkillRegistry.DeepSubject, plan: PresentationPlan,
                             answer: LookupAnswer, run: WorkRun, questions: [String],
                             answers: String?, finished: Bool = true) -> AuthoringCoordinator.Job? {
        var instructions = AuthorInstructions(presentation: run.presentation)
        instructions.plan = plan
        instructions.recipeSkill = plan.skill
        instructions.deepDive = true
        instructions.deepDiveAnswers = answers
        instructions.changeMapIsland = Self.changeMapIsland(PullRequestMaterialStore.shared.entry(board: subject.board),
                                                            on: registry.surface(for: subject.board))
        let skills = PresentationSkillRegistry.shared
        let live = skills.skillIsland(board: subject.board)
        let skillRun = skills.skillRun(forRun: run.id)
        defer { skills.finishSkillRun(run.id, reason: "phase \(skillRun?.phase ?? 1) ended") }
        // Only a finished code-change run fills the subject island; a stopped run keeps its deep-dive island and "did not check" notice.
        if finished, plan.skill.id == "code-change", let live,
           registry.surface(for: subject.board)?.document[live] != nil {
            trace("deep run fills the subject island subject=\(subject.subject) island=\(live)"
                  + " questions=\(questions.count) answered_by=\(answers == nil ? "plan" : "resumed_session")")
            fillLiveIsland(subject: subject, plan: plan, island: live, run: run, questions: questions, answers: answers)
            return nil
        }
        if answers == nil, !questions.isEmpty {
            answerLeftoverQuestions(questions, board: subject.board, plan: plan, island: live,
                                    reason: "deep run ended without answering them")
        }
        // A stopped run always keeps a deep-dive island of its own, so its "did not check" notice shows.
        if finished, let skillRun, skillRun.contract.present == nil {
            trace("deep dive island not built subject=\(subject.subject) reason=the contract names nothing"
                  + " questions=\(questions.count) answered_by=\(questions.isEmpty ? "none" : answers == nil ? "turns" : "dropped-answers")"
                  + " fills_same_island=\(plan.skill.fillsSameIsland) live_island=\(live ?? "none")")
            // A `deep_target: same-island` pack fills the island already on the board and draws its sketch field.
            if plan.skill.fillsSameIsland {
                // The Read deep run's whole output goes on the island as sections, with no rewrite.
                if plan.skill.id == "read" {
                    fillReadIsland(subject: subject, plan: plan, island: live, run: run)
                } else {
                    fillLiveIsland(subject: subject, plan: plan, island: live, run: run)
                }
            }
            if answers != nil, !questions.isEmpty {
                answerLeftoverQuestions(questions, board: subject.board, plan: plan, island: live,
                                        reason: "answers had no island to land on")
            }
            return nil
        }
        let source = AuthoringRunner.Request.Source.lookup(
            brief: run.brief, detail: answer.detail, facts: answer.facts, terms: answer.terms,
            units: answer.units, mode: answer.mode.rawValue, promise: answer.promise,
            usualAnswer: answer.usualAnswer, followUps: answer.followUps)
        let job = authoring.author(boardID: subject.board, source: source, title: skillRun?.title ?? subject.subject,
                                   parentIslandID: live, anchor: nil, reader: run.reader, form: run.form,
                                   said: run.said, records: answer.records, images: answer.images,
                                   instructions: instructions,
                                   onFinished: { [weak self] job, ok in
                                       self?.closeWorkingCard(run, board: subject.board, landedOn: job.islandID, ok: ok)
                                   })
        trace("deep dive island built subject=\(subject.subject) revision=\(subject.revision)"
              + " island=\(job?.islandID ?? "none") questions=\(questions.count) live_island=\(live ?? "none")"
              + " live_island_written=false")
        if answers != nil, !questions.isEmpty {
            if job != nil {
                skills.removeDeepQuestions(questions, board: subject.board)
            } else {
                answerLeftoverQuestions(questions, board: subject.board, plan: plan, island: live,
                                        reason: "deep-dive island was not authored")
            }
        }
        if let job {
            var result = PresentationSkillRegistry.shared.deepResult(board: subject.board)
                ?? PresentationSkillRegistry.DeepResult(subject: subject, plan: plan)
            result.islandID = job.islandID
            PresentationSkillRegistry.shared.setDeepResult(result, board: subject.board)
            // The voice says the agent's one line about what the deep dive
            // found and offers to go through it. A yes walks the island.
            PresentationSkillRegistry.shared.holdDeepDiveOffer(answer.spoken, island: job.islandID)
            trace("deep dive island offered island=\(job.islandID) chars=\(answer.spoken.count)")
        }
        return job
    }

    /// Answer now, fill later. A queued question that cannot get the deep answer is dropped with a trace line, never put back as a turn.
    func answerLeftoverQuestions(_ questions: [String], board: UUID, plan: PresentationPlan?, island: String?,
                                 reason: String) {
        guard !questions.isEmpty else { return }
        PresentationSkillRegistry.shared.removeDeepQuestions(questions, board: board)
        trace("deep run questions dropped board=\(board.uuidString.prefix(8)) count=\(questions.count)"
              + " island=\(island ?? "none") reason=\(reason) answered_when_asked=yes resent=no"
              + " plan=\(plan == nil ? "none" : "landed")")
    }

    /// `document` with a warning callout at the end of its root: the deep
    /// run's failure line. A line already there is replaced.
    static func appendingFailureLine(_ line: String, to document: String) -> String {
        let id = "deepCheckStopped"
        let statement = "\(id) = Callout(\"warning\", \"Deeper check stopped\", \(OpenUILang.string(line)))"
        return OpenUILang.upsertingRootChild(id, statement: statement, in: document)
    }

    private static func describe(_ signal: ComprehensionSignal) -> String {
        switch signal {
        case let .askedAbout(location): "askedAbout \(location)"
        case let .chose(option, _): "chose \(option.prefix(60))"
        case let .answered(correctly): "answered correctly=\(correctly)"
        case let .corrected(what): "corrected \(what.prefix(60))"
        }
    }
}

/// Whether a voice-turn island used the overview written ahead, read when its first content shows.
@MainActor
private final class PreparedFlag {
    var value = false
}
